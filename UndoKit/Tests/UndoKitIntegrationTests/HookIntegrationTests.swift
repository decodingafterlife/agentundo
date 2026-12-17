import Darwin
import Foundation
import Testing
import UndoIPC
@testable import UndoKit
import UndoTestSupport

private func write(_ path: String, _ text: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

@Suite("Claude Code hook in the agent", .temporaryAPFSVolume(sizeMegabytes: 300), .timeLimit(.minutes(5)))
struct HookEngineTests {
    private func hook(_ engine: AgentEngine, _ event: HookEvent, cwd: String?, tool: String? = nil,
                      command: String? = nil, file: String? = nil, source: String? = nil) async throws -> [SnapshotInfo] {
        let request = HookRequest(event: event, sessionID: "session-1", promptID: "p1", cwd: cwd, toolName: tool,
                                  command: command, filePath: file, source: source, time: Date())
        guard case .hook(let checkpoints) = try await engine.expect(.hook(request)) else {
            throw ScenarioFailure("no hook answer")
        }
        return checkpoints
    }

    @Test("before rm -rf: the checkpoint is in the folder holding cwd, labelled with the command, and restoring to it brings the folder back",
          .safety("R2"))
    func beforeCommand() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let project = try volume.makeScratchDirectory(named: "project").path
        #expect(mkdir(project + "/dist", 0o755) == 0)
        try write(project + "/dist/app.js", "built")
        let engine = AgentEngine(configuration: engineConfiguration(locations))
        await engine.start()
        _ = try await engine.expect(.watch(path: project, requestID: nil))

        let checkpoints = try await hook(engine, .preToolUse, cwd: project + "/src/..", tool: "Bash", command: "rm -rf dist")
        #expect(checkpoints.isEmpty)  // '..' is refused, never guessed at
        let before = try #require(try await hook(engine, .preToolUse, cwd: project, tool: "Bash", command: "rm -rf dist").first)
        #expect(before.label == "before: rm -rf dist" && before.sessionID == "session-1" && before.trigger == "checkpoint")
        #expect(!before.approximate, "\(before)")
        try FileManager.default.removeItem(atPath: project + "/dist")

        let request = RestoreRequest(paths: [project], target: .checkpoint(before.id), initiator: "cli")
        guard case .restorePreview(let preview) = try await engine.expect(.previewRestore(request)) else { Issue.record(); return }
        _ = try await engine.expect(.confirmRestore(RestoreConfirm(planHash: preview.planHash, allowDeletes: true,
                                                                   unlockLocked: false, initiator: "cli")))
        #expect(try String(contentsOfFile: project + "/dist/app.js", encoding: .utf8) == "built")
        await engine.stop()
    }

    @Test("folders: the edited file's folder (label relative to it), else cwd's, else every watched folder inside cwd, else none; session start and turn end")
    func folders() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let parent = try volume.makeScratchDirectory(named: "code").path
        let one = parent + "/one", two = parent + "/two"
        for folder in [one, two] { #expect(mkdir(folder, 0o755) == 0); try write(folder + "/a.txt", "a") }
        let outside = try volume.makeScratchDirectory(named: "elsewhere").path
        let engine = AgentEngine(configuration: engineConfiguration(locations))
        await engine.start()
        for folder in [one, two] { _ = try await engine.expect(.watch(path: folder, requestID: nil)) }
        let folders = try await engine.handle(.listFolders).get()
        guard case .folders(let list) = folders else { Issue.record(); return }
        let id = { (path: String) in list.first { $0.path.hasSuffix(path) }?.id }

        let edit = try await hook(engine, .preToolUse, cwd: outside, tool: "Edit", file: two + "/src/new.swift")
        #expect(edit.map(\.label) == ["before: Edit src/new.swift"] && edit.map(\.folderID) == [id("/two")])
        let notebook = try await hook(engine, .preToolUse, cwd: one, tool: "NotebookEdit", file: one + "/nb.ipynb")
        #expect(notebook.map(\.label) == ["before: NotebookEdit nb.ipynb"])
        let above = try await hook(engine, .preToolUse, cwd: parent, tool: "Bash", command: "git clean -fdx")
        #expect(above.map(\.folderID) == [id("/one"), id("/two")] && above.allSatisfy { $0.label == "before: git clean -fdx" })
        #expect(try await hook(engine, .preToolUse, cwd: outside, tool: "Bash", command: "ls").isEmpty)
        #expect(try await hook(engine, .preToolUse, cwd: nil, tool: "Bash", command: "ls").isEmpty)
        let started = try await hook(engine, .sessionStart, cwd: one, source: "startup")
        #expect(started.map(\.label) == ["session started (startup)"])
        let stopped = try await hook(engine, .stop, cwd: one)
        #expect(stopped.map(\.label) == ["after turn"] && stopped.first?.sessionID == "session-1")
        await engine.stop()
    }

    @Test("right after the agent starts again (login, restart, update), a hook checkpoint is complete: each folder's stream is warmed up before it reports watching",
          .safety("M88"))
    func completeAfterRestart() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let project = try volume.makeScratchDirectory(named: "project").path
        try write(project + "/a.txt", "one")
        let first = AgentEngine(configuration: engineConfiguration(locations))
        await first.start()
        _ = try await first.expect(.watch(path: project, requestID: nil))
        await first.stop()

        for round in 0..<3 {
            try write(project + "/a.txt", "round \(round)")  // changed while the agent was not running
            let engine = AgentEngine(configuration: engineConfiguration(locations))
            await engine.start()
            guard case .folders(let list) = try await engine.expect(.listFolders) else { Issue.record(); return }
            #expect(list.map(\.state) == ["watching"])
            let checkpoint = try #require(try await hook(engine, .preToolUse, cwd: project, tool: "Bash",
                                                         command: "rm -rf dist").first)
            #expect(!checkpoint.approximate, "round \(round): \(checkpoint)")
            await engine.stop()
        }
    }

    @Test("a session through its hooks: start, a command, a file it wrote, the end of the turn; grouped with its checkpoints, folder and changed path")
    func sessionThroughHooks() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let project = try volume.makeScratchDirectory(named: "project").path
        try write(project + "/a.txt", "a")
        let engine = AgentEngine(configuration: engineConfiguration(locations))
        await engine.start()
        _ = try await engine.expect(.watch(path: project, requestID: nil))
        guard case .sessions(let none) = try await engine.expect(.sessions(limit: 5)) else { Issue.record(); return }
        #expect(none.isEmpty)

        _ = try await hook(engine, .sessionStart, cwd: project, source: "startup")
        _ = try await hook(engine, .preToolUse, cwd: project, tool: "Bash", command: "make")
        try write(project + "/build.out", "built")
        let after = try #require(try await hook(engine, .stop, cwd: project).first)
        #expect(!after.approximate)
        guard case .sessions(let sessions) = try await engine.expect(.sessions(limit: 5)),
              case .folders(let folders) = try await engine.expect(.listFolders) else { Issue.record(); return }
        let session = try #require(sessions.first)
        #expect(sessions.count == 1 && session.sessionID == "session-1" && session.agent == "claude-code")
        #expect(session.hookEvents == 3 && session.missedEvents == 0 && session.checkpoints == 3)
        #expect(session.folderIDs == folders.map(\.id) && session.changedPaths == 1, "\(session)")
        #expect(session.startSource == "startup" && session.stoppedAt == session.lastEventAt && session.cwd == project)
        await engine.stop()
    }

    @Test("status carries the hook's breaker while it is open, read from its file beside the spool")
    func breakerInStatus() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let engine = AgentEngine(configuration: engineConfiguration(locations))
        await engine.start()
        guard case .status(let quiet) = try await engine.expect(.status) else { Issue.record(); return }
        #expect(quiet.hookBreaker == nil)
        let now = Date()
        for _ in 0..<3 { HookBreaker(directory: locations.spoolDirectory).recordTimeout(at: now) }
        guard case .status(let open) = try await engine.expect(.status) else { Issue.record(); return }
        #expect(open.hookBreaker?.consecutiveTimeouts == 3 && open.hookBreaker?.isOpen(at: now) == true)
        await engine.stop()
    }
}

/// Runs the test-only hook helper (the same `HookMain` as `agentundo hook claude-code`) as a process.
private struct HookProcess {
    var status: Int32
    var standardOutput: Data
    var standardError: String
    var seconds: Double

    /// The helper's report: the outcome and the seconds the hook's work took.
    var report: (outcome: String, seconds: Double)? {
        guard let line = standardError.split(separator: "\n").last(where: { $0.hasPrefix("OUTCOME ") }) else { return nil }
        let parts = line.dropFirst(8).split(separator: " ")
        guard let seconds = parts.last.flatMap({ Double($0) }) else { return nil }
        return (parts.dropLast().joined(separator: " "), seconds)
    }

    private static let queue = DispatchQueue(label: "hook-process-tests", attributes: .concurrent)

    static func helper() throws -> String {
        let helper = (try helperPath() as NSString).deletingLastPathComponent + "/UndoHookTestHelper"
        guard FileManager.default.isExecutableFile(atPath: helper) else { throw POSIXError(.ENOENT) }
        return helper
    }

    /// `input` nil: stdin is left open and never written (Claude Code hanging).
    static func run(_ input: Data?, spool: String, service: String? = nil, arguments extra: [String] = []) async throws
        -> HookProcess
    {
        let helper = try helper()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: helper)
                    process.arguments = [spool] + (service.map { [$0] } ?? []) + extra
                    let stdin = Pipe(), stdout = Pipe()
                    let errorFile = FileManager.default.temporaryDirectory.appendingPathComponent("hook-stderr-\(UUID().uuidString)")
                    FileManager.default.createFile(atPath: errorFile.path, contents: nil)
                    let errorHandle = try FileHandle(forWritingTo: errorFile)
                    defer { try? FileManager.default.removeItem(at: errorFile) }
                    process.standardInput = stdin
                    process.standardOutput = stdout
                    process.standardError = errorHandle
                    let start = Date()
                    try process.run()
                    if let input {
                        try stdin.fileHandleForWriting.write(contentsOf: input)
                        try stdin.fileHandleForWriting.close()
                    }
                    let output = stdout.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    if input == nil { try? stdin.fileHandleForWriting.close() }
                    try errorHandle.close()
                    let errors = (try? String(contentsOf: errorFile, encoding: .utf8)) ?? ""
                    continuation.resume(returning: HookProcess(status: process.terminationStatus, standardOutput: output,
                                                               standardError: errors, seconds: Date().timeIntervalSince(start)))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

@Suite("Claude Code hook processes", .exclusiveTestWork, .timeLimit(.minutes(5)))
struct HookProcessTests {
    private func spoolDirectory() throws -> String {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("hook-spool-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private func spooled(_ directory: String) throws -> [MissedCheckpoint] {
        guard let data = FileManager.default.contents(atPath: directory + "/" + MissedCheckpointSpool.fileName) else { return [] }
        return try data.split(separator: UInt8(ascii: "\n")).map { try MissedCheckpointSpool.decode(Data($0)) }
    }

    @Test("every event, and every bad input, exits 0 with nothing on stdout; with no agent a usable event is spooled",
          .safety("R4", "M51", "M57"))
    func alwaysZeroAndSilent() async throws {
        let spool = try spoolDirectory()
        defer { try? FileManager.default.removeItem(atPath: spool) }
        let usable = [HookFixtures.bash, HookFixtures.edit, HookFixtures.notebook, HookFixtures.sessionStart, HookFixtures.stop]
        let unusable = ["", "{", "[]", #"{"session_id":"s","hook_event_name":"PostToolUse"}"#, String(repeating: "x", count: 100_000)]
        for input in usable + unusable {
            let run = try await HookProcess.run(Data(input.utf8), spool: spool)
            #expect(run.status == 0, "exit \(run.status) for \(input.prefix(60))")
            #expect(run.standardOutput.isEmpty, "stdout for \(input.prefix(60))")
            #expect(run.seconds < HookTiming.limit.seconds + 1)
        }
        #expect(try spooled(spool).map(\.label) == ["before: rm -rf dist", "before: Edit /Users/u/proj/src/app.swift",
                                                    "before: NotebookEdit /Users/u/proj/nb/analysis.ipynb",
                                                    "session started (startup)", "after turn"])
    }

    @Test("Stop never makes Claude go on: exit 0 and no output whether or not a stop hook is already active, with an agent that is not running")
    func stopNeverBlocks() async throws {
        let spool = try spoolDirectory()
        defer { try? FileManager.default.removeItem(atPath: spool) }
        for active in [false, true] {
            let input = #"{"session_id":"s","cwd":"/p","hook_event_name":"Stop","stop_hook_active":\#(active)}"#
            // A Mach service nobody registered: the connection fails at once, as with no agent.
            let run = try await HookProcess.run(Data(input.utf8), spool: spool,
                                                service: "io.github.decodingafterlife.agentundo.test-absent-\(UUID().uuidString)")
            #expect(run.status == 0 && run.standardOutput.isEmpty)
            #expect(run.seconds < HookTiming.limit.seconds + 1)
        }
        #expect(try spooled(spool).map(\.label) == ["after turn", "after turn"])
    }

    @Test("a full spool: the hook still exits 0 at once with nothing on stdout, and leaves the spool as it is", .safety("M56"))
    func fullSpool() async throws {
        let spool = try spoolDirectory()
        defer { try? FileManager.default.removeItem(atPath: spool) }
        let path = spool + "/" + MissedCheckpointSpool.fileName
        let line = Data((String(repeating: "x", count: 1_023) + "\n").utf8)
        try Data(repeating: 0, count: 0).write(to: URL(fileURLWithPath: path))
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        for _ in 0..<(MissedCheckpointSpool.maxFileBytes / line.count) { try handle.write(contentsOf: line) }
        try handle.close()
        let before = try Data(contentsOf: URL(fileURLWithPath: path))
        let run = try await HookProcess.run(Data(HookFixtures.bash.utf8), spool: spool)
        #expect(run.status == 0 && run.standardOutput.isEmpty)
        #expect(run.seconds < HookTiming.limit.seconds + 1)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == before)
    }

    @Test("stdin never closed: the hook still exits 0 within its limit, having spooled nothing")
    func stdinNeverClosed() async throws {
        let spool = try spoolDirectory()
        defer { try? FileManager.default.removeItem(atPath: spool) }
        let run = try await HookProcess.run(nil, spool: spool)
        #expect(run.status == 0 && run.standardOutput.isEmpty)
        #expect(run.seconds < HookTiming.limit.seconds + 0.5, "\(run.seconds) s")
        #expect(try spooled(spool).isEmpty)
    }

    /// What is left in a breaker's directory after the hooks ran: the spool, the state and its lock.
    private func expectBreakerFiles(_ spool: String) throws -> HookBreaker.State {
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: spool)).subtracting(["calls"])
        #expect(names == [MissedCheckpointSpool.fileName, HookBreaker.fileName, "hook-breaker.lock"], "\(names.sorted())")
        let data = try Data(contentsOf: URL(fileURLWithPath: spool + "/" + HookBreaker.fileName))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(HookBreaker.State.self, from: data)  // valid, whole JSON
    }

    private func callCount(_ path: String) -> Int {
        (FileManager.default.contents(atPath: path) ?? Data()).split(separator: UInt8(ascii: "\n")).count
    }

    @Test("a hung agent, with real hook processes: three timeouts in a row open the breaker; then twenty hooks at once each spool in under 50 ms without calling it; the state file stays valid with nothing left over",
          .safety("M87", "R4"))
    func breakerAcrossProcesses() async throws {
        let spool = try spoolDirectory()
        defer { try? FileManager.default.removeItem(atPath: spool) }
        let calls = spool + "/calls"
        let hung = ["--timeout-transport", "200", calls]
        func input(_ index: Int) -> Data {
            Data(#"{"session_id":"s\#(index)","cwd":"/p","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"step \#(index)"}}"#.utf8)
        }
        for index in 0..<3 {
            let run = try await HookProcess.run(input(index), spool: spool, arguments: hung)
            #expect(run.status == 0 && run.standardOutput.isEmpty)
            #expect(run.report?.outcome == "spooled(UndoIPC.MissedCheckpointSpool.AppendResult.appended)", "\(run.standardError)")
            let state = HookBreaker(directory: URL(fileURLWithPath: spool)).read()
            #expect(state.consecutiveTimeouts == index + 1 && state.isOpen(at: Date()) == (index == 2), "after \(index + 1): \(state)")
        }
        #expect(callCount(calls) == 3)

        let runs = try await withThrowingTaskGroup(of: HookProcess.self) { group in
            for index in 3..<23 { group.addTask { try await HookProcess.run(input(index), spool: spool, arguments: hung) } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        for run in runs {
            #expect(run.status == 0 && run.standardOutput.isEmpty)
            let report = try #require(run.report, "\(run.standardError)")
            #expect(report.outcome.hasPrefix("breakerOpen(") && report.outcome.contains("appended"), "\(report.outcome)")
            #expect(report.seconds < 0.05, "\(report.seconds) s")
        }
        #expect(callCount(calls) == 3)  // the transport was never called again
        let state = try expectBreakerFiles(spool)
        #expect(state.consecutiveTimeouts == 3 && state.isOpen(at: Date()))
        let lines = try spooled(spool)
        #expect(lines.count == 23 && Set(lines.map(\.sessionID)).count == 23)
    }

    @Test("twenty hung-agent hooks at once from a closed breaker: each waits out its timeout, the breaker ends open with a valid state file and nothing left over",
          .safety("M87"))
    func concurrentTimeouts() async throws {
        let spool = try spoolDirectory()
        defer { try? FileManager.default.removeItem(atPath: spool) }
        let calls = spool + "/calls"
        let runs = try await withThrowingTaskGroup(of: HookProcess.self) { group in
            for index in 0..<20 {
                let input = Data(#"{"session_id":"s\#(index)","cwd":"/p","hook_event_name":"Stop"}"#.utf8)
                group.addTask { try await HookProcess.run(input, spool: spool, arguments: ["--timeout-transport", "200", calls]) }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(runs.allSatisfy { $0.status == 0 && $0.standardOutput.isEmpty })
        // Hooks that started after the third timeout was saved skip the transport.
        let timedOut = runs.filter { $0.report?.outcome.hasPrefix("spooled(") == true }.count
        #expect(timedOut == callCount(calls) && timedOut >= 3, "\(timedOut) timeouts, \(callCount(calls)) calls")
        let state = try expectBreakerFiles(spool)
        #expect(state.consecutiveTimeouts >= 3 && state.consecutiveTimeouts <= timedOut && state.isOpen(at: Date()), "\(state)")
        #expect(try spooled(spool).count == 20)
    }

    @Test("twenty hooks at once with no agent: every one exits 0, and the spool has twenty whole lines")
    func concurrentHooks() async throws {
        let spool = try spoolDirectory()
        defer { try? FileManager.default.removeItem(atPath: spool) }
        let runs = try await withThrowingTaskGroup(of: HookProcess.self) { group in
            for index in 0..<20 {
                let input = #"{"session_id":"s\#(index)","cwd":"/p","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"step \#(index)"}}"#
                group.addTask { try await HookProcess.run(Data(input.utf8), spool: spool) }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(runs.allSatisfy { $0.status == 0 && $0.standardOutput.isEmpty })
        let lines = try spooled(spool)
        #expect(Set(lines.map(\.label)) == Set((0..<20).map { "before: step \($0)" }))
        #expect(Set(lines.map(\.sessionID)).count == 20)
    }
}

private extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
