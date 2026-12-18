import Darwin
import Foundation
import os
import Testing
@testable import UndoCLI
import UndoIPC
import UndoTestSupport

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("breaker-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite("Hook circuit breaker", .exclusiveTestWork, .timeLimit(.minutes(5)))
struct HookBreakerTests {
    private static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("three timeouts in a row open it for five minutes; an answer closes it; after the five minutes one more timeout opens it again")
    func states() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let breaker = HookBreaker(directory: directory)
        #expect(breaker.read() == .closed && !breaker.isOpen(at: Self.t0))
        breaker.recordTimeout(at: Self.t0)
        breaker.recordTimeout(at: Self.t0 + 1)
        #expect(!breaker.isOpen(at: Self.t0 + 1))
        breaker.recordAnswer()  // an answer in between: counting starts again
        for second in 0..<2 { breaker.recordTimeout(at: Self.t0 + Double(second)) }
        #expect(!breaker.isOpen(at: Self.t0 + 2))
        breaker.recordTimeout(at: Self.t0 + 2)
        #expect(breaker.read() == HookBreaker.State(consecutiveTimeouts: 3, openUntil: Self.t0 + 302))
        #expect(breaker.isOpen(at: Self.t0 + 301) && !breaker.isOpen(at: Self.t0 + 302))
        breaker.recordTimeout(at: Self.t0 + 400)  // asked again after the five minutes: no answer
        #expect(breaker.isOpen(at: Self.t0 + 401) && breaker.read().openUntil == Self.t0 + 700)
        breaker.recordAnswer()
        #expect(breaker.read() == .closed)
    }

    @Test("a missing, garbled, oversized or symlinked state file reads as closed, and the next change replaces it")
    func unreadable() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let breaker = HookBreaker(directory: directory)
        let path = directory.appendingPathComponent(HookBreaker.fileName).path
        for contents in ["", "{", #"{"consecutive_timeouts":"x"}"#, String(repeating: " ", count: 5_000)] {
            try Data(contents.utf8).write(to: URL(fileURLWithPath: path))
            #expect(breaker.read() == .closed, "\(contents.prefix(20))")
        }
        let elsewhere = directory.appendingPathComponent("elsewhere.json").path
        try Data(#"{"consecutive_timeouts":9,"open_until":9999999999}"#.utf8).write(to: URL(fileURLWithPath: elsewhere))
        try FileManager.default.removeItem(atPath: path)
        #expect(symlink(elsewhere, path) == 0)
        #expect(breaker.read() == .closed)
        breaker.recordTimeout(at: Self.t0)
        #expect(breaker.read().consecutiveTimeouts == 1)
        #expect(try String(contentsOfFile: elsewhere, encoding: .utf8).contains("9999999999"))  // never written through
    }

    @Test("concurrent hooks share it: of forty timeouts recorded at once from many threads, every one saved counts (none overwritten); one that cannot get the lock in 20 ms is skipped, not waited for",
          .safety("M87"))
    func concurrent() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let saved = OSAllocatedUnfairLock(initialState: 0)
        DispatchQueue.concurrentPerform(iterations: 40) { _ in
            if HookBreaker(directory: directory).recordTimeout(at: Self.t0) != nil { saved.withLock { $0 += 1 } }
        }
        let count = saved.withLock { $0 }
        #expect(count >= 1)
        #expect(HookBreaker(directory: directory).read().consecutiveTimeouts == count)
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(Set(left) == [HookBreaker.fileName, "hook-breaker.lock"])  // no temporary files left
    }

    @Test("through the hook: three timeouts open it, the fourth hook spools in under 50 ms without asking the agent, and after five minutes an answer closes it",
          .safety("M87", "R4"))
    func throughTheHook() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let breaker = HookBreaker(directory: directory)
        let silent = FakeListener(exporting: FakeAgent(silent: true))
        let input = Data(HookFixtures.bash.utf8)
        for index in 0..<3 {
            let outcome = await HookRunner.handle(input: input, client: AgentClient(endpoint: silent.listener.endpoint),
                                                  spoolDirectory: directory, breaker: breaker, now: Self.t0 + Double(index),
                                                  deadline: .now + .milliseconds(150))
            #expect(outcome == .spooled(.appended))
        }
        #expect(breaker.isOpen(at: Self.t0 + 3))

        let answering = FakeAgent { _ in .success(.hook([])) }
        let server = FakeListener(exporting: answering)
        let start = ContinuousClock.now
        let skipped = await HookRunner.handle(input: input, client: AgentClient(endpoint: server.listener.endpoint),
                                              spoolDirectory: directory, breaker: breaker, now: Self.t0 + 60,
                                              deadline: .now + .seconds(2))
        let elapsed = ContinuousClock.now - start
        #expect(skipped == .breakerOpen(.appended))
        #expect(elapsed < .milliseconds(50), "\(elapsed)")
        #expect(answering.calls.isEmpty)

        let asked = await HookRunner.handle(input: input, client: AgentClient(endpoint: server.listener.endpoint),
                                            spoolDirectory: directory, breaker: breaker, now: Self.t0 + 303,
                                            deadline: .now + .seconds(2))
        #expect(asked == .answered(checkpoints: 0) && answering.calls.count == 1)
        #expect(breaker.read() == .closed)
        let lines = try Data(contentsOf: directory.appendingPathComponent(MissedCheckpointSpool.fileName))
            .split(separator: UInt8(ascii: "\n"))
        #expect(lines.count == 4)  // three timeouts and the hook the breaker skipped
    }

    @Test("an agent that answers, even 'not ready', or refuses, closes it; an agent that is not running leaves it as it is")
    func whatCounts() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let breaker = HookBreaker(directory: directory)
        let input = Data(HookFixtures.stop.utf8)
        for _ in 0..<2 { breaker.recordTimeout(at: Self.t0) }
        let absent = AgentClient(machServiceName: "io.github.decodingafterlife.agentundo.test-absent-\(UUID().uuidString)")
        _ = await HookRunner.handle(input: input, client: absent, spoolDirectory: directory, breaker: breaker,
                                    now: Self.t0, deadline: .now + .seconds(2))
        #expect(breaker.read().consecutiveTimeouts == 2)
        for answer: Result<AgentResponse, AgentError> in [.failure(.notReady(state: "starting")), .failure(.refused("no"))] {
            for _ in 0..<3 { breaker.recordTimeout(at: Self.t0) }  // open until t0 + 300
            let server = FakeListener(exporting: FakeAgent { _ in answer })
            _ = await HookRunner.handle(input: input, client: AgentClient(endpoint: server.listener.endpoint),
                                        spoolDirectory: directory, breaker: breaker, now: Self.t0 + 301,
                                        deadline: .now + .seconds(2))
            #expect(breaker.read() == .closed)
        }
    }

    @Test("status says hooks are being recorded as missed while it is open; doctor fails with when it asks again")
    func reported() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = CLITestTimes.now
        let open = HookBreaker.State(consecutiveTimeouts: 3, openUntil: now + 120)
        let agent = ScriptedAgent { call in
            switch call {
            case .status:
                return .success(.status(AgentStatusInfo(state: "running", detail: nil, agentVersion: "1.0", folders: [],
                                                        activeAlerts: 0, freeBytes: nil, lastSnapshotAt: nil, hookBreaker: open)))
            case .doctor: return .success(.doctor([DoctorCheck(name: "agent", ok: true, detail: "running")]))
            default: return .failure(.badReply)
            }
        }
        let terminal = FakeTerminal()
        var context = terminal.context(interactive: false)
        context.spoolDirectory = directory
        #expect(await CLI.run(["status"], context: context, agent: agent) == ExitCode.success.rawValue)
        #expect(terminal.out.contains("Claude Code hook: the agent is not answering"))

        _ = await CLI.run(["doctor"], context: context, agent: agent)
        #expect(terminal.out.contains("ok   Claude Code hook: the agent answers hooks"))
        for _ in 0..<3 { HookBreaker(directory: directory).recordTimeout(at: now) }
        let doctor = FakeTerminal()
        var doctorContext = doctor.context(interactive: false)
        doctorContext.spoolDirectory = directory
        #expect(await CLI.run(["doctor"], context: doctorContext, agent: agent) == ExitCode.failure.rawValue)
        #expect(doctor.out.contains("FAIL Claude Code hook: the agent did not answer 3 hooks in a row"))
    }
}
