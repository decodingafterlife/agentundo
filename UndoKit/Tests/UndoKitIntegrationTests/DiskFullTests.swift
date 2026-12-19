import Darwin
import Foundation
import GRDB
import Testing
import UndoIPC
@testable import UndoKit
import UndoTestSupport

/// Fills the volume holding `directory` with one file (`filler`, grown if it exists), in 1 MB,
/// then 4 KB, then 512-byte writes, until each size is refused with ENOSPC (any other error is
/// thrown). APFS gives the space of deleted files back lazily (CI runners: about 1.8 MB came back
/// after the volume was "full", so a small capture succeeded), so after each pass the volume is
/// flushed (`F_FULLFSYNC` ends the transaction that frees it), and passes go on until one, after a
/// pause, writes nothing. Returns the file's path.
private func fillVolume(in directory: String) async throws -> String {
    let path = directory + "/filler"
    try await offPool {
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ScenarioFailure("open filler: \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        for pass in 1... {
            var written = 0
            for size in [1 << 20, 4_096, 512] {
                let chunk = [UInt8](repeating: 0xA5, count: size)
                while true {
                    let count = chunk.withUnsafeBytes { write(fd, $0.baseAddress, size) }
                    if count > 0 { written += count; continue }
                    guard errno == ENOSPC else { throw ScenarioFailure("write filler: \(String(cString: strerror(errno)))") }
                    break
                }
            }
            if written == 0 && pass > 1 { return }
            guard pass < 20 else { throw ScenarioFailure("the volume still takes data after \(pass) passes (\(written) bytes in the last)") }
            _ = fcntl(fd, F_FULLFSYNC)
            usleep(200_000)
        }
    }
    return path
}

/// Writes a file of `bytes` (deleted later to give that much space back: on a full volume a
/// truncate can fail with ENOSPC, a deletion has not).
private func reserve(_ bytes: Int, in directory: String) async throws -> String {
    let path = directory + "/reserve"
    try await offPool { try Data(repeating: 0x5A, count: bytes).write(to: URL(fileURLWithPath: path)) }
    return path
}

private func setAttribute(_ path: String, _ name: String, _ value: String) throws {
    guard setxattr(path, name, value, value.utf8.count, 0, XATTR_NOFOLLOW) == 0 else {
        throw ScenarioFailure("setxattr \(name): \(String(cString: strerror(errno)))")
    }
}

private func write(_ path: String, _ text: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

extension ScenarioEngine {
    /// Waits until the folder's state is `state` (it is polled every 100 ms).
    @discardableResult
    func waitForState(_ state: String, timeout: Duration = .seconds(30)) async throws -> FolderInfo {
        let clock = ContinuousClock(), deadline = clock.now + timeout
        while true {
            let info = try await engine.folderInfo(folder)
            if let info, info.state == state { return info }
            guard clock.now < deadline else {
                var volume = statfs()
                let free = statfs(folder, &volume) == 0 ? Int64(volume.f_bavail) * Int64(volume.f_bsize) : -1
                throw ScenarioFailure("the folder is \(info.map { "\($0.state): \($0.detail ?? "")" } ?? "not listed"), not \(state) (\(free) bytes free)")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Checks what a full disk must never leave behind, once captures succeed again: the history
    /// passes `integrity_check`, no snapshot is pending, no `.partial` folder is in the store.
    func expectNothingHalfMade(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let journal = try #require(await engine.currentJournal)
        let (integrity, pending) = try await journal.withReader { db in
            (try String.fetchAll(db, sql: "PRAGMA integrity_check"),
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_snapshots") ?? -1)
        }
        #expect(integrity == ["ok"], sourceLocation: sourceLocation)
        #expect(pending == 0, "pending snapshots left", sourceLocation: sourceLocation)
        let root = locations.storeRoot.path
        let partial = try await offPool {
            try FileManager.default.subpathsOfDirectory(atPath: root).filter { $0.hasSuffix(".partial") }
        }
        #expect(partial.isEmpty, "left in the store: \(partial)", sourceLocation: sourceLocation)
    }
}

@Suite("Disk full", .timeLimit(.minutes(5)))
struct DiskFullTests {
    /// `folderOnly`: the only change is a new folder with an extended attribute. Measured: on a full
    /// volume the history can still take a snapshot while the folder copy's attribute cannot be
    /// written, so without care the copy was recorded without it (flagged, but kept so until the
    /// folder next changed).
    @Test("a capture on a full disk records nothing half-made, raises capture_failed and disk_low, and records every change once when there is space",
          .temporaryAPFSVolume(sizeMegabytes: 60), .safety("M83", "M29", "R6"), arguments: [false, true])
    func captureOnFullDisk(folderOnly: Bool) async throws {
        let scenario = try await ScenarioEngine(named: "project") { configuration in
            // Captures only when the test asks (checkpoints) or after a failure: the disk is full
            // by then, whatever the runner's speed.
            configuration.watchTiming = WatchTiming(quiet: .seconds(60), maximumDelay: .seconds(120),
                                                    retryDelays: [.milliseconds(300)], missingRecheck: .milliseconds(300))
            configuration.maintenanceTiming.lowSpaceThreshold = 20 * 1_048_576
        }
        let journal = try #require(await scenario.engine.currentJournal)
        try write(scenario.path("a.txt"), "one")
        try FileManager.default.createDirectory(atPath: scenario.path("tagged"), withIntermediateDirectories: false)
        try setAttribute(scenario.path("tagged"), "com.example.colour", "blue")
        try await scenario.watch()
        let before = try await scenario.checkpoint("before")
        await scenario.engine.runTick()
        #expect(try await journal.alerts(.diskLow).isEmpty, "over the 20 MB threshold")
        // Low before full (the usual way): the real free space is measured and the alert recorded.
        let fillerFolder = try scenario.volume.makeScratchDirectory(named: "filler").path
        let reserved = try await reserve(8 * 1_048_576, in: fillerFolder)
        let filler = try await fillVolume(in: fillerFolder)
        try await offPool { guard unlink(reserved) == 0 else { throw ScenarioFailure("unlink reserve") } }
        await scenario.engine.runTick()
        let low = try #require(try await journal.alerts(.diskLow).first, "disk_low under the threshold")
        let lowFree = low.details["free_bytes"] as? Int64 ?? .max
        #expect(lowFree > 0 && lowFree < 20 * 1_048_576, "\(lowFree)")
        try await offPool { guard unlink(filler) == 0 else { throw ScenarioFailure("unlink filler") } }

        if !folderOnly {
            try write(scenario.path("a.txt"), "two")
            try write(scenario.path("c.txt"), String(repeating: "c", count: 100_000))
        }
        try FileManager.default.createDirectory(atPath: scenario.path("labels"), withIntermediateDirectories: false)
        try setAttribute(scenario.path("labels"), "com.example.label", "red")
        let expected = try await scenario.digest()
        _ = try await fillVolume(in: fillerFolder)

        _ = await scenario.engine.handle(.checkpoint(path: scenario.folder, label: "on a full disk", sessionID: nil, agent: nil))
        let failing: FolderInfo
        do {
            failing = try await scenario.waitForState("failing")
        } catch {
            // Tells a volume that was not full from a folder copy recorded without its attribute.
            let entries = try await journal.history(of: "labels").filter { $0.snapshotID > before.snapshot.id }
            let copies = entries.map { entry -> String in
                guard let stored = entry.storedPath else { return "no copy, issue \(String(describing: entry.issue))" }
                var value = [UInt8](repeating: 0, count: 64)
                let length = getxattr(scenario.locations.storeRoot.path + "/" + stored, "com.example.label",
                                      &value, value.count, 0, XATTR_NOFOLLOW)
                let attribute = length >= 0 ? String(decoding: value.prefix(length), as: UTF8.self) : "missing"
                return "copy with com.example.label = \(attribute), issue \(String(describing: entry.issue))"
            }
            Issue.record("labels recorded on the full disk: \(copies.isEmpty ? "nothing" : copies.joined(separator: "; "))")
            throw error
        }
        #expect(failing.detail?.contains("the disk is full") == true, "\(failing.detail ?? "")")
        await scenario.engine.runTick()  // on a full disk: whatever it cannot write, it must not hang or damage anything

        // With space back, the next checkpoint records what failed at once (retries wait for the
        // long quiet time set above; retrying on its own is M18).
        try await offPool { guard unlink(filler) == 0 else { throw ScenarioFailure("unlink filler") } }
        let after = try await scenario.checkpoint("after")
        try await scenario.waitForState("watching")
        #expect(after.digest.differences(from: expected).isEmpty)
        let alert = try #require(try await journal.alerts(.captureFailed).first, "capture_failed raised")
        #expect(alert.details["reason"] as? String == "disk_full")
        #expect(alert.details["folder"] as? String == scenario.folder)

        // Each change recorded once, complete: the folder copy has its extended attribute.
        for path in folderOnly ? ["labels"] : ["a.txt", "c.txt", "labels"] {
            let entries = try await journal.history(of: path).filter { $0.snapshotID > before.snapshot.id }
            #expect(entries.count == 1, "\(path): \(entries.count) entries since the first checkpoint")
            #expect(entries.last?.issue == nil, "\(path): \(String(describing: entries.last?.issue))")
        }
        try await scenario.expectHistoryMatchesDisk()
        try await scenario.expectNothingHalfMade()

        try FileManager.default.removeItem(atPath: scenario.path("labels"))
        try write(scenario.path("a.txt"), "three")
        try await scenario.expectRestored(to: after)
        await scenario.stop()
    }

    @Test("a watch on a full disk is refused with the reason, leaves nothing listed or half-made, and succeeds once there is space",
          .temporaryAPFSVolume(sizeMegabytes: 60), .safety("M83"))
    func watchOnFullDisk() async throws {
        let scenario = try await ScenarioEngine(named: "project")
        let journal = try #require(await scenario.engine.currentJournal)
        try write(scenario.path("a.txt"), String(repeating: "a", count: 50_000))
        try FileManager.default.createDirectory(atPath: scenario.path("sub"), withIntermediateDirectories: false)
        try write(scenario.path("sub/b.txt"), "b")
        try setAttribute(scenario.path("sub"), "com.example.label", "green")
        let expected = try await scenario.digest()
        let filler = try await fillVolume(in: try scenario.volume.makeScratchDirectory(named: "filler").path)

        // Measured: on a full volume the folder list cannot be written, so the folder is never added.
        // (A folder added whose first copy fails is covered with an injected ENOSPC below.)
        let result = await scenario.engine.handle(.watch(path: scenario.folder, requestID: nil))
        guard case .failure(let error) = result else {
            Issue.record("a watch on a full disk succeeded: \(result)")
            return
        }
        #expect(error.description.contains("the disk is full"), "\(error)")
        #expect(try await scenario.engine.folderInfo(scenario.folder) == nil)
        #expect(try await journal.allSnapshots().isEmpty)

        try await offPool { guard unlink(filler) == 0 else { throw ScenarioFailure("unlink filler") } }
        try await scenario.watch()
        let point = try await scenario.checkpoint("after")
        #expect(point.digest.differences(from: expected).isEmpty)
        try await scenario.expectHistoryMatchesDisk()
        try await scenario.expectNothingHalfMade()
        await scenario.stop()
    }

    @Test("a folder added whose first copy fails because the disk is full stays watched, raises capture_failed, and gets its baseline once there is space",
          .temporaryAPFSVolume, .safety("M83"))
    func baselineOnFullDisk() async throws {
        let full = Switch()
        full.isOn = true
        // clonefile is what fails first on a full volume (measured): ENOSPC.
        let hooks = StoreTestHooks(cloneError: { _ in full.isOn ? ENOSPC : nil })
        try await StoreFixture.with(hooks: hooks, files: ["a.txt": "a", "sub/b.txt": "b"]) { fixture in
            let source = ScriptedEventSource()
            let watcher = Watcher(store: fixture.store, source: source, timing: fastTiming)
            let folder: Folder
            do {
                _ = try await watcher.watch(fixture.watched)
                Issue.record("the watch succeeded")
                return
            } catch let failed as BaselineFailed {
                #expect(failed.description.contains("the disk is full"), "\(failed)")
                folder = failed.folder
            }
            if case .failing(let reason) = await watcher.status(of: folder.id)?.state {
                #expect(reason.contains("the disk is full"), "\(reason)")
            } else {
                Issue.record("not failing: \(String(describing: await watcher.status(of: folder.id)))")
            }
            #expect(try await fixture.journal.allSnapshots().isEmpty)
            let alert = try #require(try await fixture.journal.alerts(.captureFailed).first)
            #expect(alert.details["reason"] as? String == "disk_full")

            full.isOn = false
            try await waitUntil("baseline recorded") {
                try await fixture.journal.allSnapshots().map(\.trigger) == [.baseline]
            }
            try await waitUntil("watching again") { await watcher.status(of: folder.id)?.state == .watching }
            #expect(try await fixture.journal.history(of: "sub/b.txt").count == 1)
            try await watcher.flush(folder: folder.id)
            await watcher.stop()
        }
    }

    @Test("a checkpoint on a folder failing because the disk is full tries again: approximate while it still fails, complete once there is space",
          .temporaryAPFSVolume, .safety("M83"))
    func checkpointWhileFailing() async throws {
        let full = Switch()
        let hooks = StoreTestHooks(cloneError: { _ in full.isOn ? ENOSPC : nil })
        try await StoreFixture.with(hooks: hooks, files: ["a.txt": "a"]) { fixture in
            let source = ScriptedEventSource()
            // Retries far apart: only the checkpoints capture.
            let timing = WatchTiming(quiet: .milliseconds(150), maximumDelay: .seconds(3), retryDelays: [.seconds(600)],
                                     missingRecheck: .milliseconds(300))
            let watcher = Watcher(store: fixture.store, source: source, timing: timing)
            let (folder, _) = try await watcher.watch(fixture.watched)
            full.isOn = true
            try fixture.write("a.txt", "b")
            source.send([.itemModified, .itemIsFile], folder: folder.path, ["a.txt"])
            await #expect(throws: WatchFailure.self) { try await watcher.flush(folder: folder.id) }
            guard case .failing = await watcher.status(of: folder.id)?.state else {
                Issue.record("not failing")
                return
            }
            let still = try await watcher.checkpoint(folder: folder.id, label: "still full", sessionID: nil, agent: nil,
                                                     deadline: .seconds(2))
            #expect(still.approximate && still.approximatePaths == ["a.txt"], "\(still)")
            #expect(still.approximateReasons == ["a.txt": [.notRecordedInTime]], "\(still)")

            full.isOn = false
            let space = try await watcher.checkpoint(folder: folder.id, label: "space", sessionID: nil, agent: nil)
            #expect(!space.approximate, "\(space)")
            #expect(await watcher.status(of: folder.id)?.state == .watching)
            #expect(try await fixture.journal.history(of: "a.txt").count == 2)
            await watcher.stop()
        }
    }
}
