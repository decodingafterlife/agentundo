import Darwin
import Foundation
import GRDB
import Testing
import UndoIPC
@testable import UndoKit
import UndoTestSupport

/// Quick timings so the engine's watchers record and retry within a test.
let engineWatchTiming = WatchTiming(quiet: .milliseconds(200), maximumDelay: .seconds(2),
                                            retryDelays: [.milliseconds(300)], missingRecheck: .milliseconds(300))

func engineConfiguration(_ locations: EngineLocations, clock: any WallClock = SystemWallClock(),
                                 license: LicenseStatus = .noKey) -> AgentEngine.Configuration {
    var maintenance = MaintenanceScheduler.Timing()
    maintenance.lowSpaceThreshold = 0  // test images are small; low space is tested elsewhere
    return AgentEngine.Configuration(locations: locations, clock: clock, watchTiming: engineWatchTiming,
                                     maintenanceTiming: maintenance, tickInterval: .seconds(3_600),
                                     heartbeatInterval: .seconds(3_600), startRetryDelays: [.milliseconds(200)],
                                     stopFlushDeadline: .seconds(10), license: { license })
}

private func write(_ url: URL, _ text: String) throws {
    try Data(text.utf8).write(to: url)
}

extension AgentEngine {
    func expect(_ call: AgentCall) async throws -> AgentResponse {
        try await handle(call).get()
    }

    func folderInfo(_ path: String) async throws -> FolderInfo? {
        guard case .folders(let folders) = try await expect(.listFolders) else { return nil }
        return folders.first { $0.path == path }
    }
}

/// Exports the engine's service on an in-process anonymous listener, as the agent does on its Mach
/// service.
final class EngineListener: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    // @unchecked: the listener and delegate are set once in init and only used by XPC afterwards.
    let listener = NSXPCListener.anonymous()
    private let delegate: AgentListenerDelegate

    init(engine: AgentEngine) {
        delegate = AgentListenerDelegate(service: AgentService(engine: engine))
        super.init()
        listener.delegate = delegate
        listener.resume()
    }

    deinit { listener.invalidate() }
}

@Suite("Agent engine", .temporaryAPFSVolume(sizeMegabytes: 300), .timeLimit(.minutes(5)))
struct AgentEngineTests {
    @Test("the clone events of a 10,000-file baseline, arriving in batches below the collapse threshold, are recorded in seconds", .safety("M10"))
    func cloneEventsInBatches() async throws {
        // As on a slow CI runner: our own clones produce an event per watched file, delivered in
        // several batches of 2,500. Checking for deletions once sorted the history per path: about
        // 60 s here with every core busy, over 300 s on CI, and stop waited for it.
        let volume = try TemporaryAPFSVolume.requireCurrent()
        try await TimingBudget.check(["4 batches of 2,500 clone events, then stop": .init(cpu: .seconds(15) * timingSlack)]) { meter in
            let locations = try volume.makeEngineLocations()
            let big = try #require(resolvedPath(try volume.makeScratchDirectory(named: "big").path))
            try await offPool {
                for directory in 0..<20 {
                    guard mkdir(big + "/d\(directory)", 0o755) == 0 else { throw POSIXError(.EIO) }
                    for file in 0..<500 { try Data("file \(file)".utf8).write(to: URL(fileURLWithPath: big + "/d\(directory)/f\(file).txt")) }
                }
            }
            let source = ScriptedEventSource()
            var configuration = engineConfiguration(locations)
            configuration.eventSource = source
            let engine = AgentEngine(configuration: configuration)
            await engine.start()
            _ = try await engine.expect(.watch(path: big, requestID: nil))
            let paths = (0..<20).flatMap { directory in (0..<500).map { "d\(directory)/f\($0).txt" } }
            try await meter.measure("4 batches of 2,500 clone events, then stop") {
                for batch in 0..<4 {
                    source.send([.itemInodeMetaMod, .itemIsFile], folder: big, Array(paths[(batch * 2_500)..<((batch + 1) * 2_500)]))
                    try await Task.sleep(for: .milliseconds(400))  // past the 200 ms quiet: each is a batch of its own
                }
                await engine.stop()
            }
        }
    }

    @Test("startup ingests the spool and records the gap; watch, checkpoint and restore go through XPC; a clean stop leaves a 'stopped' gap", .safety("M55", "M21"))
    func lifecycleOverXPC() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try volume.makeScratchDirectory(named: "project")
        try write(watched.appendingPathComponent("a.txt"), "v1")

        let engine = AgentEngine(configuration: engineConfiguration(locations))
        await engine.start()
        #expect(await engine.state == .running)
        let server = EngineListener(engine: engine)
        let client = AgentClient(endpoint: server.listener.endpoint)

        guard case .hello(let hello) = try await client.request(.hello, timeout: .seconds(5)) else { Issue.record(); return }
        #expect(hello.protocolVersion == AgentProtocol.version && hello.state == "running")
        guard case let (folder, reattached)? = (try await client.request(.watch(path: watched.path, requestID: nil), timeout: .seconds(30))).watchedFolder
        else { Issue.record(); return }
        #expect(!reattached && folder.state == "watching")

        try write(watched.appendingPathComponent("a.txt"), "v2")
        guard case .checkpoint(let checkpoint) = try await client.request(
            .checkpoint(path: watched.appendingPathComponent("a.txt").path, label: "before rm", sessionID: "s", agent: "claude"),
            timeout: .seconds(30)) else { Issue.record(); return }
        #expect(checkpoint.trigger == "checkpoint" && checkpoint.folderID == folder.id)
        let journal = try #require(await engine.currentJournal)
        #expect(try await journal.history(of: "a.txt").count == 2)  // the checkpoint flushed the edit first

        try FileManager.default.removeItem(at: watched.appendingPathComponent("a.txt"))
        guard case .restorePreview(let preview) = try await client.request(.previewRestore(RestoreRequest(paths: [watched.path], target: .snapshot(checkpoint.id), initiator: "cli")), timeout: .seconds(30))
        else { Issue.record(); return }
        #expect(preview.actions.map(\.path) == ["a.txt"])
        guard case .restoreResult(let result) = try await client.request(.confirmRestore(RestoreConfirm(
            planHash: preview.planHash, allowDeletes: false, unlockLocked: false, initiator: "cli")), timeout: .seconds(30))
        else { Issue.record(); return }
        #expect(result.isComplete)
        #expect(try String(contentsOf: watched.appendingPathComponent("a.txt"), encoding: .utf8) == "v2")
        await #expect(throws: AgentCallError.agent(.refused("this preview has expired or is unknown; preview the restore again"))) {
            _ = try await client.request(.confirmRestore(RestoreConfirm(planHash: preview.planHash, allowDeletes: false,
                                                                        unlockLocked: false, initiator: "cli")),
                                         timeout: .seconds(10))
        }
        await #expect(throws: AgentCallError.agent(.notFound("no watched folder contains /elsewhere"))) {
            _ = try await client.request(.checkpoint(path: "/elsewhere", label: nil, sessionID: nil, agent: nil), timeout: .seconds(10))
        }

        await engine.stop()
        #expect(await engine.state == .stopped)
        await #expect(throws: AgentCallError.agent(.notReady(state: "stopped"))) {
            _ = try await client.request(.listFolders, timeout: .seconds(5))
        }

        let again = AgentEngine(configuration: engineConfiguration(locations))
        await again.start()
        let reopened = try #require(await again.currentJournal)
        #expect(try await reopened.gaps().map(\.kind) == [.stopped])
        #expect(try await again.folderInfo(folder.path)?.state == "watching")
        await again.stop()
    }

    @Test("a checkpoint spooled before a folder was deleted, ingested after: restoring to it brings the folder back")
    func missedCheckpointRestores() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try volume.makeScratchDirectory(named: "project")
        let dist = watched.appendingPathComponent("dist")
        try FileManager.default.createDirectory(at: dist, withIntermediateDirectories: false)
        try write(dist.appendingPathComponent("app.js"), "built")
        let engine = AgentEngine(configuration: engineConfiguration(locations))
        await engine.start()
        _ = try await engine.expect(.watch(path: watched.path, requestID: nil))
        let journal = try #require(await engine.currentJournal)

        // The hook could not reach the agent and spooled the checkpoint; then the command ran.
        try await Task.sleep(for: .milliseconds(50))
        #expect(MissedCheckpointSpool.append(MissedCheckpoint(sessionID: "s", time: Date(), label: "Bash: rm -rf dist"),
                                             directory: locations.spoolDirectory) == .appended)
        try FileManager.default.removeItem(at: dist)
        try await waitUntil("deletion recorded") { try await journal.history(of: "dist").count == 2 }
        let before = try await journal.allSnapshots().count

        await engine.runTick()  // ingests the spool
        #expect(try await journal.allSnapshots().count == before)  // no snapshot of the folder without dist
        guard case .timeline(let timeline) = try await engine.expect(.timeline(path: watched.path, since: nil, until: nil, limit: 50))
        else { Issue.record(); return }
        let labelled = try #require(timeline.snapshots.first { !$0.missedCheckpoints.isEmpty })
        #expect(labelled.missedCheckpoints.map(\.label) == ["Bash: rm -rf dist"])
        #expect(labelled.missedCheckpoints[0].approximate && labelled.missedCheckpoints[0].gapNotice == nil)

        guard case .restorePreview(let preview) = try await engine.expect(.previewRestore(RestoreRequest(paths: [watched.path], target: .snapshot(labelled.id), initiator: "cli"))) else { Issue.record(); return }
        guard case .restoreResult(let result) = try await engine.expect(.confirmRestore(RestoreConfirm(
            planHash: preview.planHash, allowDeletes: true, unlockLocked: false, initiator: "cli"))) else { Issue.record(); return }
        #expect(result.isComplete)
        #expect(try String(contentsOf: dist.appendingPathComponent("app.js"), encoding: .utf8) == "built")
        await engine.stop()
    }

    @Test("one folder missing and one unreadable never stop the others; nothing unreadable is taken for deleted", .safety("R6", "M67"))
    func folderFailuresAreIsolated() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let gone = try volume.makeScratchDirectory(named: "gone")
        let locked = try volume.makeScratchDirectory(named: "locked")
        let fine = try volume.makeScratchDirectory(named: "fine")
        for folder in [gone, locked, fine] { try write(folder.appendingPathComponent("f.txt"), "1") }

        let engine = AgentEngine(configuration: engineConfiguration(locations))
        await engine.start()
        for folder in [gone, locked, fine] { _ = try await engine.expect(.watch(path: folder.path, requestID: nil)) }
        await engine.stop()

        try FileManager.default.removeItem(at: gone)
        #expect(chmod(locked.path, 0) == 0)
        defer { chmod(locked.path, 0o755) }

        let restarted = AgentEngine(configuration: engineConfiguration(locations))
        await restarted.start()
        #expect(await restarted.state == .running)
        try await waitUntil("folder states") {
            let states = [try await restarted.folderInfo(gone.path)?.state, try await restarted.folderInfo(locked.path)?.state,
                          try await restarted.folderInfo(fine.path)?.state]
            return states == ["missing", "access_denied", "watching"]
        }
        let journal = try #require(await restarted.currentJournal)
        try write(fine.appendingPathComponent("g.txt"), "new")
        try await waitUntil("change recorded in the healthy folder") { try await !journal.history(of: "g.txt").isEmpty }
        let deletions = try await journal.withReader {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM entries WHERE kind = 'deleted'")!
        }
        #expect(deletions == 0)
        #expect(try await journal.activeAlerts().map(\.kind).contains(AlertKind.folderAccessDenied.rawValue))

        #expect(chmod(locked.path, 0o755) == 0)
        try await waitUntil("unreadable folder watched again") { try await restarted.folderInfo(locked.path)?.state == "watching" }
        await restarted.stop()
    }

    @Test("first start: the data folder is created owner-only; a symlink in its place is refused, never followed")
    func firstStart() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let parent = try volume.makeScratchDirectory(named: "Application Support")
        let root = parent.appendingPathComponent("AgentUndo", isDirectory: true)
        let engine = AgentEngine(configuration: engineConfiguration(EngineLocations(root: root)))
        await engine.start()
        #expect(await engine.state == .running)
        var info = stat()
        #expect(lstat(root.path, &info) == 0)
        #expect(info.st_mode & S_IFMT == S_IFDIR && info.st_mode & 0o777 == 0o700 && info.st_uid == getuid())
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("history.sqlite").path))
        await engine.stop()

        // Already there with looser permissions: tightened.
        let loose = parent.appendingPathComponent("Loose", isDirectory: true)
        #expect(mkdir(loose.path, 0o755) == 0)
        let tightened = AgentEngine(configuration: engineConfiguration(EngineLocations(root: loose)))
        await tightened.start()
        #expect(await tightened.state == .running)
        #expect(lstat(loose.path, &info) == 0 && info.st_mode & 0o777 == 0o700)
        await tightened.stop()

        // A symlink at the data folder's path: refused without retrying; nothing is written where it points.
        let elsewhere = try volume.makeScratchDirectory(named: "elsewhere")
        let linked = parent.appendingPathComponent("Linked", isDirectory: true)
        #expect(symlink(elsewhere.path, linked.path) == 0)
        let refused = AgentEngine(configuration: engineConfiguration(EngineLocations(root: linked)))
        await refused.start()
        guard case .degraded(let reason, let retrying) = await refused.state else { Issue.record("not degraded"); return }
        #expect(!retrying && reason.contains("symbolic link"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
        await refused.stop()
    }

    @Test("a folder whose baseline was interrupted gets one at the next start")
    func interruptedBaseline() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try volume.makeScratchDirectory(named: "project")
        try write(watched.appendingPathComponent("a.txt"), "v1")
        // As if the agent died between adding the folder and recording its baseline.
        let startup = try await HistoryStartup.open(locations: locations, clock: SystemWallClock())
        var info = stat()
        #expect(stat(watched.path, &info) == 0)
        let path = try #require(resolvedPath(watched.path))
        let folder = try await startup.journal.addFolder(path: path, caseSensitive: false, rootInode: UInt64(info.st_ino))
        try await startup.journal.close()

        let engine = AgentEngine(configuration: engineConfiguration(locations))
        await engine.start()
        let journal = try #require(await engine.currentJournal)
        try await waitUntil("baseline recorded") { try await !journal.history(of: "a.txt").isEmpty }
        #expect(try await journal.snapshots(folder: folder.id).map(\.trigger) == [.baseline])
        await engine.stop()
    }

    @Test("a second engine on the same data folder never opens the history while the first runs; the first keeps working, and the second starts once the first stops", .safety("M86"))
    func secondEngine() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try volume.makeScratchDirectory(named: "project")
        try write(watched.appendingPathComponent("a.txt"), "v1")
        let first = AgentEngine(configuration: engineConfiguration(locations))
        await first.start()
        #expect(await first.state == .running)
        _ = try await first.expect(.watch(path: watched.path, requestID: nil))

        // Opening the history removes a new history's temporary files: a second engine that got
        // that far would delete this one.
        let leftover = locations.root.appendingPathComponent("history.creating-\(UUID().uuidString).sqlite")
        try write(leftover, "being built")
        var config = engineConfiguration(locations)
        config.startRetryDelays = [.milliseconds(100)]
        let second = AgentEngine(configuration: config)
        await second.start()
        #expect(await second.state == .degraded(reason: "another AgentUndo agent is running", retrying: true))
        #expect(await second.currentJournal == nil)
        #expect(try await second.handle(.listFolders) == .failure(.notReady(state: await second.state.summary)))
        try await Task.sleep(for: .milliseconds(500))  // a few retries
        #expect(await second.state == .degraded(reason: "another AgentUndo agent is running", retrying: true))
        #expect(FileManager.default.fileExists(atPath: leftover.path))

        // The first is unaffected: a change is recorded and checkpointed.
        try write(watched.appendingPathComponent("a.txt"), "v2")
        _ = try await first.expect(.checkpoint(path: watched.path, label: "after the second start", sessionID: nil, agent: nil))
        let journal = try #require(await first.currentJournal)
        try await waitUntil("v2 recorded") { try await journal.history(of: "a.txt").count == 2 }

        // Once the first stops, the second's retry takes the lock and opens the history.
        await first.stop()
        try await waitUntil("the second running") { await second.state == .running }
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
        await second.stop()
    }

    @Test("a database from a newer AgentUndo stops the engine without retrying; another error is retried until it clears", .safety("M77"))
    func degradedStarts() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let newer = try volume.makeEngineLocations()
        var migrator = HistorySchema.migrator
        migrator.registerMigration("from-a-newer-version") { _ in }
        try await Journal.open(at: newer.databaseURL, clock: SystemWallClock(), migrator: migrator).close()
        let engine = AgentEngine(configuration: engineConfiguration(newer))
        await engine.start()
        guard case .degraded(_, let retrying) = await engine.state else { Issue.record("not degraded"); return }
        #expect(!retrying)
        #expect(try await engine.handle(.listFolders) == .failure(.notReady(state: await engine.state.summary)))
        guard case .status(let status) = try await engine.expect(.status) else { Issue.record(); return }
        #expect(status.state == "degraded" && status.detail != nil)

        // The process-wide iCloud policy could not be set: never watches, never retries.
        var refused = engineConfiguration(try volume.makeEngineLocations())
        refused.refusal = "the iCloud placeholder policy could not be set"
        let unsafe = AgentEngine(configuration: refused)
        await unsafe.start()
        #expect(await unsafe.state == .degraded(reason: "the iCloud placeholder policy could not be set", retrying: false))
        #expect(await unsafe.currentJournal == nil)

        // The data folder cannot be written: retried, and running once it can.
        let blocked = try volume.makeEngineLocations()
        #expect(chmod(blocked.root.path, 0o500) == 0)
        let retried = AgentEngine(configuration: engineConfiguration(blocked))
        await retried.start()
        guard case .degraded(_, true) = await retried.state else { Issue.record("not retrying"); return }
        #expect(chmod(blocked.root.path, 0o700) == 0)
        try await waitUntil("running after the retry") { await retried.state == .running }
        await retried.stop()
    }

    @Test("corruption reported while running: watching stops, the history is restored from the backup, and watching resumes", .safety("M78"))
    func corruptionWhileRunning() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try volume.makeScratchDirectory(named: "project")
        try write(watched.appendingPathComponent("a.txt"), "v1")
        let damage = Switch()
        let databasePath = locations.databaseURL.path
        let engine = AgentEngine(configuration: engineConfiguration(locations), hooks: EngineTestHooks(afterTearDown: {
            guard damage.isOn else { return }
            // Every page after the header becomes garbage.
            let fd = open(databasePath, O_WRONLY)
            guard fd >= 0 else { return }
            let junk = [UInt8](repeating: 0xA5, count: 4096 * 8)
            _ = pwrite(fd, junk, junk.count, 4096)
            close(fd)
        }))
        await engine.start()
        _ = try await engine.expect(.watch(path: watched.path, requestID: nil))
        let journal = try #require(await engine.currentJournal)
        try await journal.makeBackup(in: locations.backupsDirectory)

        damage.isOn = true
        await engine.report(DatabaseError(resultCode: .SQLITE_CORRUPT))
        #expect(await engine.state == .running)
        let recovered = try #require(await engine.currentJournal)
        let alert = try #require(try await recovered.activeAlerts().first { $0.kind == AlertKind.databaseRecovered.rawValue })
        #expect(alert.detail?.contains("backup_date") == true)
        #expect(try await recovered.gaps().last?.kind == .recovered)
        let kept = try FileManager.default.contentsOfDirectory(atPath: locations.root.path)
        #expect(kept.contains { $0.hasPrefix("history.damaged-") })

        try write(watched.appendingPathComponent("b.txt"), "after")
        try await waitUntil("watching resumed") { try await !recovered.history(of: "b.txt").isEmpty }

        // Reported again within the hour, with a database that would pass its checks: replaced
        // anyway, and the current database set aside, never deleted.
        damage.isOn = false
        let damagedBefore = kept.filter { $0.hasPrefix("history.damaged-") && $0.hasSuffix(".sqlite") }.count
        await engine.report(DatabaseError(resultCode: .SQLITE_CORRUPT))
        #expect(await engine.state == .running)
        let after = try FileManager.default.contentsOfDirectory(atPath: locations.root.path)
        #expect(after.filter { $0.hasPrefix("history.damaged-") && $0.hasSuffix(".sqlite") }.count == damagedBefore + 1)
        let again = try #require(await engine.currentJournal)
        let reason = try #require(try await again.activeAlerts().first { $0.kind == AlertKind.databaseRecovered.rawValue }?.detail)
        #expect(reason.contains("again within an hour") && reason.contains("backup_date"))
        await engine.stop()
    }

    @Test("unwatch keeps the history; watching the same folder again reattaches it, after the window a new history starts")
    func unwatchAndRewatch() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try volume.makeScratchDirectory(named: "project")
        try write(watched.appendingPathComponent("a.txt"), "v1")
        let clock = TestWallClock(Date())
        let engine = AgentEngine(configuration: engineConfiguration(locations, clock: clock))
        await engine.start()
        guard case let (folder, _)? = (try await engine.expect(.watch(path: watched.path, requestID: nil))).watchedFolder else { Issue.record(); return }
        #expect(try await engine.handle(.unwatch(path: watched.path, keepHistory: false))
            == .failure(.refused("deleting a folder's history needs confirmation in the AgentUndo app")))
        guard case .unwatched = try await engine.expect(.unwatch(path: watched.path, keepHistory: true)) else { Issue.record(); return }
        #expect(try await engine.folderInfo(folder.path) == nil)

        try write(watched.appendingPathComponent("a.txt"), "v2")  // changed while not watched
        clock.advance(by: 3 * 86_400)
        guard case let (back, reattached)? = (try await engine.expect(.watch(path: watched.path, requestID: nil))).watchedFolder else { Issue.record(); return }
        #expect(reattached && back.id == folder.id)
        let journal = try #require(await engine.currentJournal)
        #expect(try await journal.history(of: "a.txt").count == 2)
        #expect(try await journal.gaps().contains { $0.kind == .unwatched && $0.folderID == folder.id })

        // Unwatched past the Free window: cleanup forgets it and removes its store folder.
        let uuid = try #require(try await journal.folder(folder.id)).uuid
        #expect(FileManager.default.fileExists(atPath: locations.storeRoot.appendingPathComponent(uuid).path))
        _ = try await engine.expect(.unwatch(path: watched.path, keepHistory: true))
        clock.advance(by: 8 * 86_400)
        await engine.runTick()
        #expect(try await journal.folder(folder.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: locations.storeRoot.appendingPathComponent(uuid).path))
        guard case let (fresh, freshReattached)? = (try await engine.expect(.watch(path: watched.path, requestID: nil))).watchedFolder else { Issue.record(); return }
        #expect(!freshReattached)
        #expect(try #require(try await journal.folder(fresh.id)).uuid != uuid)
        #expect(try await journal.history(of: "a.txt").count == 1)  // a new baseline, nothing older
        await engine.stop()
    }

    @Test("before sleep, pending changes are recorded at once; sleep records no gap")
    func sleep() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try volume.makeScratchDirectory(named: "project")
        var configuration = engineConfiguration(locations)
        configuration.watchTiming = WatchTiming(quiet: .seconds(60), maximumDelay: .seconds(120))
        let engine = AgentEngine(configuration: configuration)
        await engine.start()
        _ = try await engine.expect(.watch(path: watched.path, requestID: nil))
        let journal = try #require(await engine.currentJournal)
        try write(watched.appendingPathComponent("late.txt"), "written just before the lid closed")
        try await Task.sleep(for: .milliseconds(300))  // seen by FSEvents, far from settled
        await engine.willSleep()
        #expect(try await !journal.history(of: "late.txt").isEmpty)
        await engine.didWake(asleepFor: 36_000)
        #expect(try await journal.gaps().isEmpty)
        await engine.stop()
    }
}

/// `realpath(3)`, outside test macros: Swift 6.2 and 6.3 cannot expand a multi-statement closure
/// with `$0` inside `#require`.
private func resolvedPath(_ path: String) -> String? {
    guard let real = realpath(path, nil) else { return nil }
    defer { free(real) }
    return String(cString: real)
}

extension AgentResponse {
    /// The folder and whether it was reattached, for a `.watched` response.
    var watchedFolder: (folder: FolderInfo, reattached: Bool)? {
        if case .watched(let result) = self { (result.folder, result.reattached) } else { nil }
    }
}
