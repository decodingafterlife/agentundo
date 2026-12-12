import Darwin
import Foundation
import os
import Testing
@testable import UndoCLI
import UndoIPC
@testable import UndoKit
import UndoTestSupport

/// Captures what a command writes; never a terminal.
private final class CapturedOutput: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (out: "", err: ""))

    var out: String { state.withLock { $0.out } }
    var err: String { state.withLock { $0.err } }

    func context(currentDirectory: String) -> CLIContext {
        CLIContext(out: { line in self.state.withLock { $0.out += line + "\n" } },
                   err: { text in self.state.withLock { $0.err += text } },
                   readLine: { nil }, isInteractive: false, stderrIsTerminal: false,
                   currentDirectory: currentDirectory, home: "/nonexistent-home", version: "test",
                   executablePath: "/nonexistent-bin/agentundo", path: "")
    }

    /// The `result` of a `--json` run.
    func result() throws -> [String: Any] {
        let object = try #require(try JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: Any])
        return try #require(object["result"] as? [String: Any])
    }
}

private func canonical(_ url: URL) throws -> String {
    try #require(Session.realPath(url.path))
}

/// The same path through the `/var` symlink (like `/tmp` for `/private/tmp`).
private func otherSpelling(_ path: String) throws -> String {
    try #require(path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : nil)
}

private func write(_ path: String, _ text: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

@Suite("CLI end to end", .temporaryAPFSVolume(sizeMegabytes: 300), .timeLimit(.minutes(5)))
struct CLIEndToEndTests {
    /// Runs one command against the engine over XPC, as the installed CLI does.
    private func run(_ arguments: [String], _ client: AgentClient, in directory: String) async -> (Int32, CapturedOutput) {
        let output = CapturedOutput()
        let code = await CLI.run(arguments, context: output.context(currentDirectory: directory), agent: client)
        return (code, output)
    }

    @Test("watch, checkpoint, timeline, restore without and with --yes, undo, and refused targets, all through run() over XPC", .safety("M01", "R3"))
    func endToEnd() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try canonical(try volume.makeScratchDirectory(named: "project"))
        let src = watched + "/src"
        #expect(mkdir(src, 0o755) == 0)
        try write(src + "/a.txt", "v1")
        try write(src + "/b.txt", "b")

        let engine = AgentEngine(configuration: engineConfiguration(locations))
        await engine.start()
        let server = EngineListener(engine: engine)
        let client = AgentClient(endpoint: server.listener.endpoint)

        // Relative to the working directory, as typed in a shell.
        let parent = (watched as NSString).deletingLastPathComponent
        let name = (watched as NSString).lastPathComponent
        var (code, output) = await run(["watch", name], client, in: parent)
        #expect(code == 0, "\(output.err)")
        #expect(output.out.contains("Watching \(watched): 2 files"))

        try write(src + "/a.txt", "v2")
        let journal = try #require(await engine.currentJournal)
        try await waitUntil("edit recorded") { try await journal.history(of: "src/a.txt").count == 2 }
        (code, output) = await run(["checkpoint", watched, "--label", "before rm", "--json"], client, in: "/")
        #expect(code == 0, "\(output.err)")
        let checkpointID = try #require(try output.result()["id"] as? Int64)

        try FileManager.default.removeItem(atPath: src)
        try await waitUntil("deletion recorded") { try await journal.history(of: "src").count == 2 }

        (code, output) = await run(["timeline", name + "/src/a.txt", "--json"], client, in: parent)
        #expect(code == 0, "\(output.err)")
        let versions = try #require(try output.result()["versions"] as? [[String: Any]])
        #expect(versions.compactMap { $0["kind"] as? String } == ["deleted", "file", "file"])

        // Without a terminal and without --yes: refused, nothing changed.
        (code, output) = await run(["restore", src, "--at", "checkpoint:\(checkpointID)"], client, in: "/")
        #expect(code == ExitCode.notConfirmed.rawValue)
        #expect(output.out.contains("src/a.txt") && access(src, F_OK) != 0)

        (code, output) = await run(["restore", src, "--at", "checkpoint:\(checkpointID)", "--yes", "--json"], client, in: "/")
        #expect(code == 0, "\(output.out) \(output.err)")
        #expect(try String(contentsOfFile: src + "/a.txt", encoding: .utf8) == "v2")
        let undo = try #require(try output.result()["undoCommand"] as? String)
        #expect(undo.hasPrefix("agentundo restore \(src) --at before-restore:"))

        // The printed undo command works as printed (the arguments after "agentundo").
        let undoArguments = Array(undo.split(separator: " ").dropFirst().map(String.init)) + ["--yes"]
        (code, output) = await run(undoArguments, client, in: "/")
        #expect(code == 0, "\(output.out) \(output.err)")
        #expect(access(src, F_OK) != 0)

        // A snapshot that is not a checkpoint, or not a before-restore one, is refused for that form.
        let baseline = try #require(try await journal.allSnapshots().first { $0.trigger == .baseline }).id
        (code, output) = await run(["restore", src, "--at", "checkpoint:\(baseline)", "--dry-run"], client, in: "/")
        #expect(code == ExitCode.refused.rawValue && output.err.contains("is not a checkpoint"))
        (code, output) = await run(["restore", src, "--at", "before-restore:\(checkpointID)", "--dry-run"], client, in: "/")
        #expect(code == ExitCode.refused.rawValue && output.err.contains("not the snapshot a restore saved first"))
        (code, _) = await run(["restore", src, "--at", "snapshot:\(baseline)", "--dry-run"], client, in: "/")
        #expect(code == 0)

        // A path in no watched folder, and paths in two folders.
        (code, output) = await run(["restore", "/", "--at", "snapshot:1", "--dry-run"], client, in: "/")
        #expect(code == ExitCode.refused.rawValue && output.err.contains("no watched folder contains /"))

        (code, output) = await run(["unwatch", watched], client, in: "/")
        #expect(code == 0, "\(output.err)")
        (code, output) = await run(["list", "--json"], client, in: "/")
        #expect(code == 0 && output.out.contains(#""result":[]"#))
        await engine.stop()
    }

    @Test("watch refuses a folder inside or containing a watched one, also through a symlink or another spelling", .safety("M59"))
    func overlapRefused() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let outer = try canonical(try volume.makeScratchDirectory(named: "outer"))
        let inner = outer + "/inner"
        #expect(mkdir(inner, 0o755) == 0)
        #expect(mkdir(inner + "/deeper", 0o755) == 0)
        let elsewhere = try canonical(try volume.makeScratchDirectory(named: "elsewhere"))
        #expect(symlink(inner + "/deeper", elsewhere + "/link") == 0)

        let engine = AgentEngine(configuration: engineConfiguration(locations))
        await engine.start()
        _ = try await engine.expect(.watch(path: inner, requestID: nil))

        #expect(await engine.handle(.watch(path: outer, requestID: nil))
            == .failure(.refused(WatchRefusal.containsWatched(folder: outer, watched: inner).description)))
        #expect(await engine.handle(.watch(path: inner + "/deeper", requestID: nil))
            == .failure(.refused(WatchRefusal.insideWatched(folder: inner + "/deeper", watched: inner).description)))
        // Through a symlink: the folder it leads to is inside the watched one.
        #expect(await engine.handle(.watch(path: elsewhere + "/link", requestID: nil))
            == .failure(.refused(WatchRefusal.insideWatched(folder: inner + "/deeper", watched: inner).description)))
        // The same folder under another spelling (/var/… for /private/var/…).
        #expect(await engine.handle(.watch(path: try otherSpelling(inner), requestID: nil))
            == .failure(.refused(WatchRefusal.alreadyWatched(inner).description)))
        // A folder beside it is fine.
        guard case .watched = try await engine.expect(.watch(path: elsewhere, requestID: nil)) else { Issue.record(); return }
        let journal = try #require(await engine.currentJournal)
        #expect(try await journal.folders().map(\.path).sorted() == [elsewhere, inner].sorted())
        await engine.stop()
    }

    @Test("a folder the agent cannot read is refused before anything is recorded")
    func unreadableRefused() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let closed = try canonical(try volume.makeScratchDirectory(named: "closed"))
        try write(closed + "/a.txt", "a")
        #expect(chmod(closed, 0o000) == 0)
        defer { chmod(closed, 0o755) }

        let engine = AgentEngine(configuration: engineConfiguration(locations))
        await engine.start()
        #expect(await engine.handle(.watch(path: closed, requestID: nil))
            == .failure(.refused("you do not have permission to read \(closed), so AgentUndo cannot copy it")))
        let journal = try #require(await engine.currentJournal)
        #expect(try await journal.folders().isEmpty)
        #expect(try await journal.allSnapshots().isEmpty)
        let storeContents = try FileManager.default.contentsOfDirectory(atPath: locations.storeRoot.path)
        #expect(storeContents.isEmpty, "\(storeContents)")
        await engine.stop()
    }

    @Test("progress during a 10,000-file baseline counts up while copying, and is gone once the watch is done")
    func baselineProgress() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let big = try canonical(try volume.makeScratchDirectory(named: "big"))
        try await offPool {
            for directory in 0..<20 {
                let path = big + "/d\(directory)"
                guard mkdir(path, 0o755) == 0 else { throw POSIXError(.EIO) }
                for file in 0..<500 { try Data("file \(file)".utf8).write(to: URL(fileURLWithPath: path + "/f\(file).txt")) }
            }
        }
        let engine = AgentEngine(configuration: engineConfiguration(locations))
        await engine.start()
        let watch = Task { await engine.handle(.watch(path: big, requestID: "r1")) }
        var seen: [ProgressInfo] = []
        while true {
            if case .success(.progress(let progress?)) = await engine.handle(.progress(requestID: "r1")) {
                seen.append(progress)
            } else if !seen.isEmpty {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let result = await watch.value
        guard case .success(.watched(let watched)) = result else { Issue.record("\(result)"); return }
        #expect(watched.files == 10_000 && !watched.reattached)
        let copying = seen.filter { $0.phase == "copying" }.map(\.files)
        #expect(copying.contains { $0 > 0 && $0 < 10_000 }, "progress seen: \(seen.map { "\($0.phase) \($0.files)" })")
        #expect(copying == copying.sorted())
        #expect(await engine.handle(.progress(requestID: "r1")) == .success(.progress(nil)))
        await engine.stop()
    }

    @Test("paths are found in their watched folder under another spelling, through a symlink, and when missing")
    func pathResolution() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try canonical(try volume.makeScratchDirectory(named: "project"))
        let spelled = try otherSpelling(watched)
        try write(watched + "/a.txt", "a")
        let elsewhere = try canonical(try volume.makeScratchDirectory(named: "elsewhere"))
        #expect(symlink(watched, elsewhere + "/link") == 0)

        let engine = AgentEngine(configuration: engineConfiguration(locations))
        await engine.start()
        _ = try await engine.expect(.watch(path: watched, requestID: nil))
        for path in [spelled + "/a.txt", elsewhere + "/link/a.txt", elsewhere + "/link/gone/b.txt"] {
            guard case .checkpoint(let snapshot) = try await engine.expect(.checkpoint(path: path, label: nil, sessionID: nil, agent: nil))
            else { Issue.record(); return }
            #expect(snapshot.trigger == "checkpoint", "\(path)")
        }
        guard case .timeline(let timeline) = try await engine.expect(.timeline(path: elsewhere + "/link", since: nil, until: nil, limit: 10))
        else { Issue.record(); return }
        #expect(timeline.folderPath == watched && timeline.snapshots.count == 4)
        guard case .pathHistory(let history) = try await engine.expect(.timeline(path: spelled + "/A.TXT", since: nil, until: nil, limit: 10))
        else { Issue.record(); return }
        #expect(history.relativePath == "a.txt" && history.versions.map(\.kind) == ["file"])
        #expect(await engine.handle(.checkpoint(path: elsewhere + "/x", label: nil, sessionID: nil, agent: nil))
            == .failure(.notFound("no watched folder contains \(elsewhere)/x")))
        #expect(await engine.handle(.checkpoint(path: watched + "/../project", label: nil, sessionID: nil, agent: nil))
            == .failure(.refused("\(watched)/../project contains '..'; give the path without it")))
        await engine.stop()
    }

    @Test("the timeline lists the gaps in its range with the snapshots")
    func timelineGaps() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try canonical(try volume.makeScratchDirectory(named: "project"))
        try write(watched + "/a.txt", "a")
        // A run before the folder is watched: its gap does not concern the folder.
        let before = AgentEngine(configuration: engineConfiguration(locations))
        await before.start()
        await before.stop()
        let engine = AgentEngine(configuration: engineConfiguration(locations))
        await engine.start()
        _ = try await engine.expect(.watch(path: watched, requestID: nil))
        await engine.stop()
        try write(watched + "/a.txt", "changed while stopped")

        let again = AgentEngine(configuration: engineConfiguration(locations))
        await again.start()
        let journal = try #require(await again.currentJournal)
        try await waitUntil("rescan recorded") { try await journal.history(of: "a.txt").count == 2 }
        guard case .timeline(let timeline) = try await again.expect(.timeline(path: watched, since: nil, until: nil, limit: 50))
        else { Issue.record(); return }
        #expect(timeline.gaps.map(\.kind) == ["stopped"])
        #expect(timeline.snapshots.map(\.trigger) == ["rescan", "baseline"])
        let gap = try #require(timeline.gaps.first)
        #expect(gap.startedAt <= gap.endedAt && timeline.snapshots[1].createdAt <= gap.endedAt)
        // A range after the gap leaves it out.
        guard case .timeline(let later) = try await again.expect(.timeline(path: watched, since: gap.endedAt.addingTimeInterval(0.001),
                                                                           until: nil, limit: 50))
        else { Issue.record(); return }
        #expect(later.gaps.isEmpty && later.snapshots.map(\.trigger) == ["rescan"])

        // Unwatched, a restart meanwhile, watched again: the folder's own gap covers the restart.
        _ = try await again.expect(.unwatch(path: watched, keepHistory: true))
        await again.stop()
        let third = AgentEngine(configuration: engineConfiguration(locations))
        await third.start()
        _ = try await third.expect(.watch(path: watched, requestID: nil))
        guard case .timeline(let rewatched) = try await third.expect(.timeline(path: watched, since: nil, until: nil, limit: 50))
        else { Issue.record(); return }
        #expect(rewatched.gaps.map(\.kind) == ["unwatched", "stopped"])
        await third.stop()
    }
}
