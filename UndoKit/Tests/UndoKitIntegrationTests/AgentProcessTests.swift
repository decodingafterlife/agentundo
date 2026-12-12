import Darwin
import Foundation
import Testing
@testable import UndoKit
import UndoTestSupport

/// The helper running the engine as the agent does, in its own process.
private final class EngineProcess: @unchecked Sendable {
    // @unchecked: `process` and `pipe` are set in init; `output` is only read and written on `queue`.
    let process = Process()
    private let pipe = Pipe()
    private let queue = DispatchQueue(label: "AgentProcessTests.output")
    private var output = ""

    init(_ arguments: [String], environment: [String: String] = [:]) throws {
        process.executableURL = URL(fileURLWithPath: try helperPath())
        process.arguments = arguments
        if !environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        }
        process.standardOutput = pipe
        // At end of file the handler is called again and again with no data (measured: 2 million
        // calls in 2 s, a whole core) until it is removed. Removed there, and the object is not kept
        // alive by its own handler.
        pipe.fileHandleForReading.readabilityHandler = { [weak self, queue] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            queue.async { self?.output += String(decoding: data, as: UTF8.self) }
        }
        try process.run()
    }

    var text: String { queue.sync { output } }

    func waitFor(_ line: String, timeout: Duration = .seconds(60)) async throws {
        try await waitUntil(line, timeout: timeout) { self.text.contains(line + "\n") }
    }

    /// CPU time the process used so far, in seconds.
    func cpuSeconds() throws -> Double {
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(process.processIdentifier, RUSAGE_INFO_V2, $0)
            }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticks = Double(info.ri_user_time + info.ri_system_time)
        return ticks * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }

    /// Waits for the process to exit; returns its status, or nil if it was still running at the
    /// deadline (it is then killed).
    func exitStatus(within deadline: Duration) async throws -> Int32? {
        let end = ContinuousClock.now + deadline
        while process.isRunning {
            if ContinuousClock.now >= end {
                kill(process.processIdentifier, SIGKILL)
                return nil
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return process.terminationStatus
    }

    func kill9() { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
}

@Suite("Agent process", .exclusiveTestWork, .timeLimit(.minutes(5)))
struct AgentProcessTests {
    @Test("SIGTERM records pending changes and a clean stop well within launchd's limit; the next start records a 'stopped' gap", .safety("M21"))
    func sigterm() async throws {
        let fixture = try StartupVolumeFixture()
        defer { fixture.remove() }
        try fixture.write("a.txt", "v1")
        let engine = try EngineProcess([fixture.locations.root.path, fixture.watched, "engine"])
        defer { engine.kill9() }
        try await engine.waitFor("RUNNING")
        try await Task.sleep(for: .seconds(1))  // the baseline is recorded; now change files and stop at once
        try fixture.write("a.txt", "v2")
        try fixture.write("new.txt", "made just before the stop")
        let start = ContinuousClock.now
        kill(engine.process.processIdentifier, SIGTERM)
        let status = try await engine.exitStatus(within: .seconds(20))
        let elapsed = ContinuousClock.now - start
        #expect(status == 0)
        #expect(engine.text.contains("STOPPED-CLEAN"))
        #expect(elapsed < .seconds(10))
        print("SIGTERM to exit, with the stop's marker flush: \(elapsed)")

        let startup = try await HistoryStartup.open(locations: fixture.locations, clock: SystemWallClock())
        let journal = startup.journal
        #expect(try await journal.history(of: "new.txt").count == 1)
        #expect(try await journal.history(of: "a.txt").count == 2)
        let gap = try #require(try await journal.beginRun())
        #expect(gap.kind == .stopped)
        try await journal.close()
    }

    @Test("at rest with three watched folders, the agent's engine uses under 0.1% of a CPU")
    func idleCost() async throws {
        let fixture = try StartupVolumeFixture()
        defer { fixture.remove() }
        var folders: [String] = []
        for name in ["one", "two", "three"] {
            let folder = fixture.directory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try await offPool {
                for index in 0..<200 { try Data(count: 4096).write(to: folder.appendingPathComponent("f\(index)")) }
            }
            folders.append(folder.path)
        }
        let engine = try EngineProcess([fixture.locations.root.path, folders.joined(separator: "|"), "engine"])
        defer { engine.kill9() }
        try await engine.waitFor("RUNNING")
        // At rest means after the startup work: the captures that follow each baseline (the
        // baseline's own clones show up as FSEvents) take longer on a slow runner. Wait until a
        // 2 s window is within budget, for at most a minute.
        var quiet = false
        for _ in 0..<30 where !quiet {
            let start = try engine.cpuSeconds()
            try await Task.sleep(for: .seconds(2))
            quiet = try engine.cpuSeconds() - start < 0.002 * timingSlack
        }
        #expect(quiet, "the engine never came to rest within a minute")
        let before = try engine.cpuSeconds()
        try await Task.sleep(for: .seconds(10))
        let used = try engine.cpuSeconds() - before
        print("engine at rest: \(used) s CPU in 10 s")
        #expect(used < 0.01 * timingSlack)  // 0.1% of 10 s
        kill(engine.process.processIdentifier, SIGTERM)
        #expect(try await engine.exitStatus(within: .seconds(20)) == 0)
    }

    @Test("measurement (UNDO_MEASURE_CPU=1): engine CPU at rest and while 20,000 files are written, FSEvents latency 0.02 s and 0.05 s",
          .enabled(if: ProcessInfo.processInfo.environment["UNDO_MEASURE_CPU"] == "1"))
    func cpuByLatency() async throws {
        for latency in ["0.02", "0.05"] {
            let fixture = try StartupVolumeFixture()
            defer { fixture.remove() }
            try fixture.write("seed.txt", "seed")
            let engine = try EngineProcess([fixture.locations.root.path, fixture.watched, "engine"],
                                           environment: ["UNDO_TEST_FSEVENTS_LATENCY": latency])
            defer { engine.kill9() }
            try await engine.waitFor("RUNNING")
            try await waitForRest(engine)
            var before = try engine.cpuSeconds()
            try await Task.sleep(for: .seconds(10))
            let idle = try engine.cpuSeconds() - before

            let watched = fixture.watched
            before = try engine.cpuSeconds()
            let start = ContinuousClock.now
            try await offPool {
                let block = [UInt8](repeating: 0x61, count: 1_024)
                for directory in 0..<20 {
                    let folder = watched + "/d\(directory)"
                    guard mkdir(folder, 0o755) == 0 else { throw POSIXError(.EIO) }
                    for index in 0..<1_000 {
                        let fd = open(folder + "/f\(index).txt", O_WRONLY | O_CREAT | O_TRUNC, 0o644)
                        guard fd >= 0, Darwin.write(fd, block, block.count) == block.count else { throw POSIXError(.EIO) }
                        close(fd)
                    }
                }
            }
            let written = ContinuousClock.now - start
            let duringWrites = try engine.cpuSeconds() - before
            try await waitForRest(engine)
            let total = try engine.cpuSeconds() - before
            kill(engine.process.processIdentifier, SIGTERM)
            #expect(try await engine.exitStatus(within: .seconds(20)) == 0)
            let journal = try await HistoryStartup.open(locations: fixture.locations, clock: SystemWallClock()).journal
            let recorded = try await journal.history(of: "d19/f999.txt").count
            try await journal.close()
            print(String(format: "latency %@ s: at rest %.4f s CPU in 10 s; 20,000 files written in %.1f s: %.2f s CPU while writing, %.2f s until at rest again (last file recorded: %@)",
                         latency, idle, Double(written.components.seconds) + Double(written.components.attoseconds) / 1e18,
                         duringWrites, total, recorded == 1 ? "yes" : "no"))
            #expect(recorded == 1)
        }
    }

    /// Waits until a 2 s window costs the engine under 2 ms of CPU, for at most two minutes.
    private func waitForRest(_ engine: EngineProcess) async throws {
        for _ in 0..<60 {
            let start = try engine.cpuSeconds()
            try await Task.sleep(for: .seconds(2))
            if try engine.cpuSeconds() - start < 0.002 { return }
        }
        Issue.record("the engine never came to rest")
    }

    @Test("the agent's process-wide policy never downloads iCloud placeholders", .safety("M58"))
    func ioPolicy() async throws {
        let fixture = try StartupVolumeFixture()
        defer { fixture.remove() }
        let helper = try EngineProcess([fixture.locations.root.path, fixture.watched, "policy"])
        #expect(try await helper.exitStatus(within: .seconds(10)) == 0)
        #expect(helper.text.contains("POLICY OFF"))
    }
}
