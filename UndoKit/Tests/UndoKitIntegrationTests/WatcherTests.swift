import Darwin
import Foundation
import os
import Testing
@testable import UndoKit
import UndoIPC
import UndoTestSupport

/// Short times, so tests do not wait the production 1.5 s for every batch.
let fastTiming = WatchTiming(quiet: .milliseconds(150), maximumDelay: .seconds(3), renameHold: .milliseconds(300),
                             retryDelays: [.milliseconds(100)], missingRecheck: .milliseconds(200))

struct Timeout: Error, CustomStringConvertible {
    var what: String
    var description: String { "timed out waiting for \(what)" }
}

/// Polls `condition` until it holds; never a fixed sleep. Generous deadline for loaded CI runners.
func waitUntil(_ what: String, timeout: Duration = .seconds(20), _ condition: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while try await !condition() {
        guard ContinuousClock.now < deadline else { throw Timeout(what: what) }
        try await Task.sleep(for: .milliseconds(20))
    }
}

extension Journal {
    /// Every snapshot, oldest first.
    func allSnapshots() async throws -> [Snapshot] {
        try await withReader { try Snapshot.fetchAll($0, sql: "SELECT * FROM snapshots ORDER BY id") }
    }

    /// Every entry recorded for `path`, oldest first.
    func history(of path: String) async throws -> [Entry] {
        try await withReader {
            try Entry.fetchAll($0, sql: "SELECT * FROM entries WHERE rel_path = ? ORDER BY id", arguments: [path])
        }
    }
}

/// Holds the store's copy of one file until the test releases it. It blocks the store's own file
/// queue (as a slow copy would), never the concurrency pool.
final class CloneGate: Sendable {
    let name: String
    private let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)
    /// (armed, already held once)
    private let state: OSAllocatedUnfairLock<(armed: Bool, done: Bool)>

    /// An unarmed gate lets copies through until `arm()` (a baseline copies the file too).
    init(_ name: String, armed: Bool = true) {
        self.name = name
        state = OSAllocatedUnfairLock(initialState: (armed, false))
    }

    func arm() { state.withLock { $0.armed = true } }

    /// Called from the clone hook: waits there the first time `path` is copied once armed.
    func pass(_ path: String) {
        guard path == name, state.withLock({ state in
            guard state.armed, !state.done else { return false }
            state.done = true
            return true
        }) else { return }
        entered.signal()
        _ = released.wait(timeout: .now() + 60)
    }

    func waitUntilEntered() async throws {
        let entered = entered, name = name
        try await offPool {
            guard entered.wait(timeout: .now() + 20) == .success else { throw Timeout(what: "the copy of \(name)") }
        }
    }

    func release() { released.signal() }
}

/// A clone-error switch a test turns on and off while the store runs.
final class Switch: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)
    var isOn: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}

// MARK: - Scripted events

@Suite("Watcher with scripted events", .temporaryAPFSVolume(sizeMegabytes: 300), .timeLimit(.minutes(5)))
struct ScriptedWatcherTests {
    private func run(hooks: StoreTestHooks = StoreTestHooks(), files: [String: String] = [:],
                     prepare: (StoreFixture) throws -> Void = { _ in },
                     _ body: (StoreFixture, ScriptedEventSource, Watcher, Folder) async throws -> Void) async throws {
        try await StoreFixture.with(hooks: hooks, files: files) { fixture in
            try prepare(fixture)
            let source = ScriptedEventSource()
            let watcher = Watcher(store: fixture.store, source: source, timing: fastTiming)
            do {
                let (folder, _) = try await watcher.watch(fixture.watched)
                try await body(fixture, source, watcher, folder)
                await watcher.stop()
            } catch {
                await watcher.stop()
                throw error
            }
        }
    }

    @Test("changes are recorded once events settle, with the last event ID saved alongside")
    func settles() async throws {
        try await run { fixture, source, watcher, folder in
            try fixture.write("a.txt", "one")
            source.send([.itemCreated, .itemIsFile], folder: folder.path, ["a.txt"])
            try await waitUntil("a.txt recorded") { try await !fixture.journal.history(of: "a.txt").isEmpty }
            let snapshot = try #require(try await fixture.journal.allSnapshots().last)
            #expect(snapshot.trigger == .change)
            #expect(try await fixture.journal.folder(folder.id)?.lastEventID == source.currentID)
            #expect(await watcher.status(of: folder.id)?.captures == 1)
        }
    }

    @Test("flush records pending changes at once, without waiting for them to settle")
    func flushNow() async throws {
        try await StoreFixture.with { fixture in
            let source = ScriptedEventSource()
            let slow = WatchTiming(quiet: .seconds(60), maximumDelay: .seconds(120))
            let watcher = Watcher(store: fixture.store, source: source, timing: slow)
            let (folder, _) = try await watcher.watch(fixture.watched)
            try fixture.write("now.txt", "x")
            source.send([.itemCreated, .itemIsFile], folder: folder.path, ["now.txt"])
            try await watcher.flush(folder: folder.id)
            #expect(try await fixture.journal.history(of: "now.txt").count == 1)
            await watcher.stop()
        }
    }

    @Test("dropped events or wrapped IDs: the whole folder is rescanned and every unreported change is found", .safety("M08"),
          arguments: [FileEventFlags.userDropped, .kernelDropped, .eventIDsWrapped])
    func droppedEvents(_ flag: FileEventFlags) async throws {
        try await run(files: ["edit.txt": "v1", "gone.txt": "x", "old.txt": "y", "src/deep/a.c": "a"]) { fixture, source, watcher, folder in
            // Real changes that are never reported.
            try fixture.write("new.txt", "new")
            try append(fixture.path("edit.txt"), " v2")
            try remove(fixture.path("gone.txt"))
            try move(fixture.path("old.txt"), fixture.path("renamed.txt"))
            try fixture.write("src/deep/b.c", "b")
            source.send([FileEvent(path: folder.path, flags: flag, id: 0)])
            try await watcher.flush(folder: folder.id)
            let status = try #require(await watcher.status(of: folder.id))
            #expect(status.fullRescans == 1)
            #expect(try await fixture.journal.allSnapshots().last?.trigger == .rescan)
            #expect(try await fixture.journal.history(of: "renamed.txt").last?.movedFrom == "old.txt")
            try await fixture.expectHistoryMatchesDisk(folder.id)
        }
    }

    @Test("MustScanSubDirs on a subfolder rescans that subfolder only", .safety("M09"))
    func mustScanSubfolder() async throws {
        try await run(files: ["src/a.c": "a", "docs/a.md": "a"]) { fixture, source, watcher, folder in
            try fixture.write("src/b.c", "b")
            try fixture.write("docs/b.md", "b")  // never reported, and outside the subfolder
            source.send([.mustScanSubDirs], folder: folder.path, ["src"])
            try await watcher.flush(folder: folder.id)
            #expect(try await fixture.journal.history(of: "src/b.c").count == 1)
            #expect(try await fixture.journal.history(of: "docs/b.md").isEmpty)
            #expect(await watcher.status(of: folder.id)?.fullRescans == 0)
        }
    }

    @Test("coalesced events (one per path, every flag set, in any order) record exactly the final state", .safety("M11"))
    func coalescedEvents() async throws {
        try await run(files: ["c.txt": "c", "keep.txt": "k"], prepare: { fixture in
            for index in 0..<200 { try fixture.write("lib/f\(index).txt", "\(index)") }
        }) { fixture, source, watcher, folder in
            #expect(try await fixture.journal.history(of: "lib/f199.txt").count == 1)
            let before = try await fixture.journal.allSnapshots().count
            // What happened: create a, rename it to b, edit b, delete c, rename lib to vendor.
            try fixture.write("a.txt", "a")
            try move(fixture.path("a.txt"), fixture.path("b.txt"))
            try append(fixture.path("b.txt"), "+")
            try remove(fixture.path("c.txt"))
            try move(fixture.path("lib"), fixture.path("vendor"))
            // What is reported: everything coalesced into one event per path, out of order.
            let every: FileEventFlags = [.itemCreated, .itemRemoved, .itemRenamed, .itemModified, .itemIsFile]
            source.send(every, folder: folder.path, ["vendor", "c.txt", "b.txt", "lib", "a.txt"])
            try await watcher.flush(folder: folder.id)
            #expect(try await fixture.journal.allSnapshots().count == before + 1)
            #expect(try await fixture.journal.history(of: "vendor/f7.txt").last?.movedFrom == "lib/f7.txt")
            #expect(try await fixture.journal.history(of: "a.txt").isEmpty)  // never recorded: it no longer exists
            try await fixture.expectHistoryMatchesDisk(folder.id)
        }
    }

    @Test("ignored paths' events record nothing")
    func ignoredEvents() async throws {
        try await run { fixture, source, watcher, folder in
            let before = try await fixture.journal.allSnapshots().count
            try fixture.write("node_modules/x/index.js", "x")
            try fixture.write(".DS_Store", "x")
            source.send([.itemCreated, .itemIsFile], folder: folder.path, ["node_modules/x/index.js", ".DS_Store"])
            try await watcher.flush(folder: folder.id)
            #expect(try await fixture.journal.allSnapshots().count == before)
        }
    }

    @Test("after a clean stop, watching resumes from the saved event ID and the replay is recorded as found after restart", .safety("M15"))
    func resume() async throws {
        try await StoreFixture.with(files: ["a.txt": "a"]) { fixture in
            let source = ScriptedEventSource()
            let first = Watcher(store: fixture.store, source: source, timing: fastTiming)
            let (folder, _) = try await first.watch(fixture.watched)
            await first.stop()
            let saved = try #require(try await fixture.journal.folder(folder.id)?.lastEventID)

            try fixture.write("while-stopped.txt", "x")
            // FSEvents keeps what happened meanwhile, and replays it to a subscription from the saved ID.
            source.record([.itemCreated, .itemIsFile], folder: folder.path, ["while-stopped.txt"])
            let second = Watcher(store: fixture.store, source: source, timing: fastTiming)
            try await second.start()
            #expect(source.subscriptions.last?.since == saved)
            try await second.flush(folder: folder.id)
            let status = try #require(await second.status(of: folder.id))
            #expect(status.resumes == 1 && status.fullRescans == 0)
            #expect(try await fixture.journal.allSnapshots().last?.trigger == .rescan)
            try await fixture.expectHistoryMatchesDisk(folder.id)
            await second.stop()
        }
    }

    @Test("the volume UUID saved when a folder is watched is not overwritten by the first batch")
    func volumeUUIDKept() async throws {
        try await StoreFixture.with(files: ["a.txt": "a"]) { fixture in
            let source = ScriptedEventSource()
            // No quiet time: the first batch (the stream's HistoryDone) is recorded as soon as the
            // actor is free, including while watching is still saving the folder's event state.
            let eager = WatchTiming(quiet: .zero, maximumDelay: .zero, renameHold: .zero, retryDelays: [.milliseconds(100)])
            for index in 0..<20 {
                let path = try fixture.volume.makeScratchDirectory(named: "eager\(index)").path
                let watcher = Watcher(store: fixture.store, source: source, timing: eager)
                let (folder, _) = try await watcher.watch(path)
                try await watcher.flush(folder: folder.id)
                await watcher.stop()
                #expect(try await fixture.journal.folder(folder.id)?.deviceUUID == source.deviceUUID, "attempt \(index)")
            }
        }
    }

    enum Untrusted: String, CaseIterable, Sendable {
        case savedIDNewerThanCurrent, volumeUUIDChanged, noVolumeUUID
    }

    @Test("when the saved event history cannot be trusted, the folder is rescanned at start and nothing is missed", .safety("M16"),
          arguments: Untrusted.allCases)
    func untrustedHistory(_ reason: Untrusted) async throws {
        try await StoreFixture.with(files: ["a.txt": "a", "b.txt": "b"]) { fixture in
            let source = ScriptedEventSource()
            let first = Watcher(store: fixture.store, source: source, timing: fastTiming)
            let (folder, _) = try await first.watch(fixture.watched)
            await first.stop()

            try fixture.write("new.txt", "n")
            try remove(fixture.path("b.txt"))
            switch reason {
            case .savedIDNewerThanCurrent:
                try await fixture.journal.setEventState(folder: folder.id, lastEventID: source.currentID + 1_000,
                                                        deviceUUID: source.deviceUUID)
            case .volumeUUIDChanged: source.deviceUUID = "ANOTHER-VOLUME"
            case .noVolumeUUID: source.deviceUUID = nil
            }
            let second = Watcher(store: fixture.store, source: source, timing: fastTiming)
            try await second.start()
            try await second.flush(folder: folder.id)
            #expect(await second.status(of: folder.id)?.fullRescans == 1)
            #expect(await second.status(of: folder.id)?.resumes == 0)
            #expect(source.subscriptions.last?.since == source.currentID)  // from now, not the saved ID
            #expect(try await fixture.journal.allSnapshots().last?.trigger == .rescan)
            try await fixture.expectHistoryMatchesDisk(folder.id)
            await second.stop()
        }
    }

    @Test("a folder moved away is marked missing, keeps its history, records no deletions, and is watched again when back", .safety("M19", "R6"))
    func missingFolder() async throws {
        try await run(files: ["a.txt": "a"]) { fixture, source, watcher, folder in
            let snapshots = try await fixture.journal.allSnapshots().count
            try move(fixture.watched, fixture.watched + "-away")
            source.send([FileEvent(path: folder.path, flags: .rootChanged, id: 0)])
            try await waitUntil("missing") { await watcher.status(of: folder.id)?.state == .missing }
            #expect(try await fixture.journal.activeAlerts().contains { $0.kind == AlertKind.folderMissing.rawValue })
            #expect(try await fixture.journal.allSnapshots().count == snapshots)  // nothing recorded as deleted

            #expect(FileManager.default.createFile(atPath: fixture.watched + "-away/added-while-away.txt", contents: Data("x".utf8)))
            try move(fixture.watched + "-away", fixture.watched)
            try await waitUntil("watched again") { await watcher.status(of: folder.id)?.state == .watching }
            try await watcher.flush(folder: folder.id)
            #expect(try await fixture.journal.history(of: "added-while-away.txt").count == 1)
            try await fixture.expectHistoryMatchesDisk(folder.id)
        }
    }

    @Test("a different folder at the watched path is not taken for it", .safety("M20"))
    func replacedFolder() async throws {
        try await run(files: ["a.txt": "a"]) { fixture, source, watcher, folder in
            try move(fixture.watched, fixture.watched + "-away")
            #expect(mkdir(fixture.watched, 0o755) == 0)
            try fixture.write("impostor.txt", "x")
            source.send([FileEvent(path: folder.path, flags: .rootChanged, id: 0)])
            try await waitUntil("replaced") { await watcher.status(of: folder.id)?.state == .replaced }
            #expect(try await fixture.journal.activeAlerts().contains { $0.kind == AlertKind.folderReplaced.rawValue })
            #expect(try await fixture.journal.history(of: "impostor.txt").isEmpty)
            #expect(try await fixture.journal.history(of: "a.txt").last?.kind == .file)
        }
    }

    @Test("a checkpoint includes every change whose event precedes its marker, even while a capture is running: two at once both wait, and one whose deadline passes is not complete",
          .safety("M79"))
    func flushWaitsForEveryEarlierEvent() async throws {
        let first = CloneGate("first.txt"), second = CloneGate("second.txt"), third = CloneGate("third.txt")
        let hooks = StoreTestHooks(cloneError: { path in first.pass(path); second.pass(path); third.pass(path); return nil })
        try await StoreFixture.with(hooks: hooks) { fixture in
            let source = ScriptedEventSource()
            // No quiet time: the watcher's own timer starts the next capture the moment one ends.
            let timing = WatchTiming(quiet: .zero, maximumDelay: .seconds(3), renameHold: .milliseconds(300),
                                     retryDelays: [.milliseconds(100)], missingRecheck: .milliseconds(200))
            let watcher = Watcher(store: fixture.store, source: source, timing: timing)
            let (folder, _) = try await watcher.watch(fixture.watched)

            // A capture is running, held while it copies first.txt...
            try fixture.write("first.txt", "1")
            source.send([.itemCreated, .itemIsFile], folder: folder.path, ["first.txt"])
            try await first.waitUntilEntered()
            // ...when second.txt changes, and then two checkpoints start.
            try fixture.write("second.txt", "2")
            source.send([.itemCreated, .itemIsFile], folder: folder.path, ["second.txt"])
            let returned = Locked(0)
            let flushes = (0..<2).map { _ in
                Task {
                    let complete = try await watcher.flush(folder: folder.id)
                    returned.value += 1
                    return complete
                }
            }
            try await Task.sleep(for: .milliseconds(300))  // both checkpoints are waiting by now
            first.release()
            // Whoever starts it, the next capture holds second.txt: neither checkpoint may return yet.
            try await second.waitUntilEntered()
            try await Task.sleep(for: .milliseconds(300))
            #expect(returned.value == 0, "a checkpoint returned before a change made before it was recorded")
            second.release()
            for flush in flushes { #expect(try await flush.value, "the checkpoint was not complete") }
            #expect(try await fixture.journal.history(of: "second.txt").count == 1)

            // A capture that outlasts the checkpoint's deadline: the checkpoint is not complete.
            try fixture.write("third.txt", "3")
            source.send([.itemCreated, .itemIsFile], folder: folder.path, ["third.txt"])
            try await third.waitUntilEntered()
            let release = Task { try await Task.sleep(for: .seconds(3)); third.release() }
            let start = ContinuousClock.now
            let complete = try await watcher.flush(folder: folder.id, deadline: .milliseconds(300))
            #expect(!complete, "a checkpoint past its deadline was reported complete")
            #expect(ContinuousClock.now - start < .seconds(2), "the deadline was not kept")
            third.release()
            release.cancel()
            try await waitUntil("third.txt recorded") { try await fixture.journal.history(of: "third.txt").count == 1 }

            // A marker that never comes: what has arrived is still recorded, and the flush is not complete.
            source.withholdFlushes = true
            try fixture.write("fourth.txt", "4")
            source.send([.itemCreated, .itemIsFile], folder: folder.path, ["fourth.txt"])
            #expect(try await !watcher.flush(folder: folder.id, markerWait: .milliseconds(500)))
            #expect(try await fixture.journal.history(of: "fourth.txt").count == 1)
            await watcher.stop()
        }
    }

    /// The watcher records a capture the moment its changes arrive (no quiet time), as when an
    /// agent's edit is still being copied when its next command's checkpoint comes.
    private static let eagerTiming = WatchTiming(quiet: .zero, maximumDelay: .seconds(3), renameHold: .milliseconds(300),
                                                 retryDelays: [.milliseconds(100)], missingRecheck: .milliseconds(200))

    @Test("a hook checkpoint waits until an edit made before it is copied; the command after it (rm -rf) is not in it, and restoring to it brings the folder back with the edit",
          .safety("M79", "M80", "R4"))
    func hookCheckpointWaitsForTheEdit() async throws {
        let gate = CloneGate("dir/a.txt", armed: false)
        let hooks = StoreTestHooks(cloneError: { path in gate.pass(path); return nil })
        try await StoreFixture.with(hooks: hooks, files: ["dir/a.txt": "v1", "keep.txt": "k"]) { fixture in
            let source = ScriptedEventSource()
            let watcher = Watcher(store: fixture.store, source: source, timing: Self.eagerTiming)
            let (folder, _) = try await watcher.watch(fixture.watched)
            gate.arm()

            try fixture.write("dir/a.txt", "v2")
            source.send([.itemModified, .itemIsFile], folder: folder.path, ["dir/a.txt"])
            try await gate.waitUntilEntered()  // the edit's capture is copying it
            let returned = Locked(false)
            let checkpoint = Task {
                let snapshot = try await watcher.checkpoint(folder: folder.id, label: "before: rm -rf dir", sessionID: "s",
                                                            agent: "claude-code", markerWait: HookTiming.markerWait,
                                                            deadline: HookTiming.checkpointDeadline)
                returned.value = true
                return snapshot
            }
            try await Task.sleep(for: .milliseconds(400))
            #expect(!returned.value, "the hook returned before the edit made before it was copied")
            gate.release()
            let snapshot = try await checkpoint.value
            #expect(!snapshot.approximate && snapshot.approximatePaths.isEmpty)
            let versions = try await fixture.journal.history(of: "dir/a.txt")
            #expect(versions.count == 2 && versions.allSatisfy { $0.snapshotID < snapshot.id }, "\(versions)")

            // The agent's command runs once the hook has returned.
            try FileManager.default.removeItem(atPath: fixture.path("dir"))
            source.send([.itemRemoved, .itemIsFile], folder: folder.path, ["dir/a.txt"])
            source.send([.itemRemoved, .itemIsDir], folder: folder.path, ["dir"])
            try await watcher.flush(folder: folder.id)
            #expect(try await fixture.journal.history(of: "dir/a.txt").last?.kind == .deleted)
            await watcher.stop()

            try await fixture.restore(folder.id, to: .snapshot(snapshot.id))
            #expect(try contents(fixture.path("dir/a.txt")) == "v2")
        }
    }

    @Test("a hook checkpoint whose 2 s limit passes while the edit is still being copied is approximate, lists the path, and never includes the rm -rf that follows it",
          .safety("M80", "R4"))
    func hookCheckpointPastItsLimit() async throws {
        let gate = CloneGate("dir/a.txt", armed: false)
        let hooks = StoreTestHooks(cloneError: { path in gate.pass(path); return nil })
        try await StoreFixture.with(hooks: hooks, files: ["dir/a.txt": "v1", "keep.txt": "k"]) { fixture in
            let source = ScriptedEventSource()
            let watcher = Watcher(store: fixture.store, source: source, timing: Self.eagerTiming)
            let (folder, _) = try await watcher.watch(fixture.watched)
            gate.arm()

            try fixture.write("dir/a.txt", "v2")
            source.send([.itemModified, .itemIsFile], folder: folder.path, ["dir/a.txt"])
            try await gate.waitUntilEntered()
            let start = ContinuousClock.now
            // The 2 s limit, made to pass sooner.
            let snapshot = try await watcher.checkpoint(folder: folder.id, label: "before: rm -rf dir", sessionID: "s",
                                                        agent: "claude-code", markerWait: HookTiming.markerWait,
                                                        deadline: .milliseconds(500))
            #expect(ContinuousClock.now - start < .milliseconds(1_500), "the limit was not kept")
            #expect(snapshot.approximate && snapshot.approximatePaths == ["dir/a.txt"], "\(snapshot)")
            #expect(snapshot.approximateReasons == ["dir/a.txt": [.notRecordedInTime]], "\(snapshot)")

            // The agent's command runs; then the held copy goes on and finds the folder gone.
            try FileManager.default.removeItem(atPath: fixture.path("dir"))
            source.send([.itemRemoved, .itemIsFile], folder: folder.path, ["dir/a.txt"])
            source.send([.itemRemoved, .itemIsDir], folder: folder.path, ["dir"])
            gate.release()
            try await waitUntil("the deletion recorded") {
                try await fixture.journal.history(of: "dir/a.txt").last?.kind == .deleted
            }
            let later = try await fixture.journal.history(of: "dir/a.txt").filter { $0.snapshotID > 1 }
            #expect(later.allSatisfy { $0.snapshotID > snapshot.id }, "recorded before the checkpoint: \(later)")
            await watcher.stop()

            // The folder comes back as last recorded before the checkpoint: the edit could not be copied in time.
            try await fixture.restore(folder.id, to: .snapshot(snapshot.id))
            #expect(try contents(fixture.path("dir/a.txt")) == "v1")
            #expect(try contents(fixture.path("keep.txt")) == "k")
        }
    }

    @Test("a change made after a checkpoint's marker that a running capture copies before its event arrives is not in the checkpoint: listed, shown at its version before",
          .safety("M80"))
    func changeAfterTheMarkerReadByARunningCapture() async throws {
        let gate = CloneGate("a.txt", armed: false)
        let late = Locked<(@Sendable () -> Void)?>(nil)
        let hooks = StoreTestHooks(cloneError: { path in gate.pass(path); return nil },
                                   afterCopy: { copied in if copied == 2 { late.value?(); late.value = nil } })
        try await StoreFixture.with(hooks: hooks, files: ["a.txt": "a1", "b.txt": "b1"]) { fixture in
            let source = ScriptedEventSource()
            let watcher = Watcher(store: fixture.store, source: source, timing: Self.eagerTiming)
            let (folder, _) = try await watcher.watch(fixture.watched)
            gate.arm()

            try fixture.write("a.txt", "a2")
            try fixture.write("b.txt", "b2")
            source.send([.itemModified, .itemIsFile], folder: folder.path, ["a.txt", "b.txt"])
            try await gate.waitUntilEntered()  // copying a.txt; b.txt is next
            let checkpoint = Task {
                try await watcher.checkpoint(folder: folder.id, label: "before", sessionID: "s", agent: "claude-code",
                                             markerWait: HookTiming.markerWait, deadline: HookTiming.checkpointDeadline)
            }
            try await Task.sleep(for: .milliseconds(200))  // its marker has come
            // Another program changes b.txt after the marker; the capture copies the new version, and
            // only then does the change's event arrive.
            try fixture.write("b.txt", "b3")
            late.value = { source.send([.itemModified, .itemIsFile], folder: folder.path, ["b.txt"]) }
            gate.release()
            let snapshot = try await checkpoint.value
            #expect(snapshot.approximate && snapshot.approximatePaths == ["b.txt"], "\(snapshot)")
            #expect(snapshot.approximateReasons == ["b.txt": [.changedAfterMarker]], "\(snapshot)")
            try await watcher.flush(folder: folder.id)
            #expect(try await fixture.journal.history(of: "b.txt").last.map { $0.snapshotID > snapshot.id } == true)
            await watcher.stop()

            try await fixture.restore(folder.id, to: .snapshot(snapshot.id))
            #expect(try contents(fixture.path("a.txt")) == "a2")  // the change before the marker
            #expect(try contents(fixture.path("b.txt")) == "b1")  // never b3
        }
    }

    @Test("a capture widened because its folder was renamed after a checkpoint's marker keeps every change after the marker out of the checkpoint; the renames are recorded after it",
          .safety("M80", "M12"))
    func widenedCaptureDuringACheckpoint() async throws {
        let gate = CloneGate("lib/a.txt", armed: false)
        let late = Locked<(@Sendable () -> Void)?>(nil)
        let hooks = StoreTestHooks(cloneError: { path in gate.pass(path); return nil },
                                   afterCopy: { _ in late.value?(); late.value = nil })
        try await StoreFixture.with(hooks: hooks, files: ["lib/a.txt": "a1", "lib/b.txt": "b1", "other.txt": "o1"]) { fixture in
            let source = ScriptedEventSource()
            let watcher = Watcher(store: fixture.store, source: source, timing: Self.eagerTiming)
            let (folder, _) = try await watcher.watch(fixture.watched)
            gate.arm()

            try fixture.write("lib/a.txt", "a2")
            try fixture.write("lib/b.txt", "b2")
            source.send([.itemModified, .itemIsFile], folder: folder.path, ["lib/a.txt", "lib/b.txt"])
            try await gate.waitUntilEntered()  // copying lib/a.txt; lib/b.txt is next
            let checkpoint = Task {
                try await watcher.checkpoint(folder: folder.id, label: "before", sessionID: "s", agent: "claude-code",
                                             markerWait: HookTiming.markerWait, deadline: HookTiming.checkpointDeadline)
            }
            try await Task.sleep(for: .milliseconds(200))  // its marker has come
            // After the marker: lib is renamed (the capture finds it gone at lib/b.txt and widens to
            // the whole folder) and other.txt changes; their events arrive while it copies.
            var info = stat()
            #expect(stat(fixture.path("lib"), &info) == 0)
            #expect(rename(fixture.path("lib"), fixture.path("src")) == 0)
            try fixture.write("other.txt", "o2")
            let inode = UInt64(info.st_ino)
            late.value = {
                source.send([.itemRenamed, .itemIsDir], folder: folder.path, ["lib"], inode: inode)
                source.send([.itemRenamed, .itemIsDir], folder: folder.path, ["src"], inode: inode)
                source.send([.itemModified, .itemIsFile], folder: folder.path, ["other.txt"])
            }
            gate.release()
            let snapshot = try await checkpoint.value
            #expect(snapshot.approximate && snapshot.approximatePaths.contains("other.txt"), "\(snapshot)")
            #expect(Set(snapshot.approximateReasons.keys) == Set(snapshot.approximatePaths), "\(snapshot)")
            #expect(!snapshot.approximateReasons.values.joined().contains(.markerTimeout), "\(snapshot)")
            try await watcher.flush(folder: folder.id)
            await watcher.stop()

            // Every change after the marker came after the checkpoint.
            let state = try await fixture.tree(folder.id, at: snapshot)
            #expect(!state.keys.contains { $0 == "src" || $0.hasPrefix("src/") }, "\(state.keys.sorted())")
            for path in ["lib/a.txt", "lib/b.txt", "other.txt"] {
                #expect(state[path].map { $0.kind != .deleted } == true, "\(path)")
            }
            // Recorded after it: the renames, paired, and other.txt's change.
            for name in ["a.txt", "b.txt"] {
                let newest = try #require(try await fixture.journal.history(of: "src/" + name).last)
                #expect(newest.movedFrom == "lib/" + name && newest.snapshotID > snapshot.id)
            }
            #expect(try await fixture.journal.history(of: "other.txt").last.map { $0.snapshotID > snapshot.id } == true)

            try await fixture.restore(folder.id, to: .snapshot(snapshot.id))
            #expect(try contents(fixture.path("other.txt")) == "o1")  // never o2
            #expect(try contents(fixture.path("lib/b.txt")).hasPrefix("b"))
            #expect(["a1", "a2"].contains(try contents(fixture.path("lib/a.txt"))))  // a version before the marker
            #expect(!FileManager.default.fileExists(atPath: fixture.path("src")))
        }
    }

    @Test("a deletion made after a checkpoint's marker that a running capture finds before its event arrives is not in the checkpoint",
          .safety("M80"))
    func deletionAfterTheMarkerFoundByARunningCapture() async throws {
        let gate = CloneGate("dir/a.txt", armed: false)
        let late = Locked<(@Sendable () -> Void)?>(nil)
        let hooks = StoreTestHooks(cloneError: { path in gate.pass(path); return nil },
                                   afterCopy: { _ in late.value?(); late.value = nil })
        try await StoreFixture.with(hooks: hooks, files: ["dir/a.txt": "a1", "dir/b.txt": "b1"]) { fixture in
            let source = ScriptedEventSource()
            let watcher = Watcher(store: fixture.store, source: source, timing: Self.eagerTiming)
            let (folder, _) = try await watcher.watch(fixture.watched)
            gate.arm()

            try fixture.write("dir/a.txt", "a2")
            source.send([.itemModified, .itemIsDir], folder: folder.path, ["dir"])  // the capture walks all of dir
            try await gate.waitUntilEntered()
            let checkpoint = Task {
                try await watcher.checkpoint(folder: folder.id, label: "before", sessionID: "s", agent: "claude-code",
                                             markerWait: HookTiming.markerWait, deadline: HookTiming.checkpointDeadline)
            }
            try await Task.sleep(for: .milliseconds(200))  // its marker has come
            // Deleted after the marker; the capture finds it gone, and only then does the event arrive.
            try FileManager.default.removeItem(atPath: fixture.path("dir/b.txt"))
            late.value = { source.send([.itemRemoved, .itemIsFile], folder: folder.path, ["dir/b.txt"]) }
            gate.release()
            let snapshot = try await checkpoint.value
            #expect(snapshot.approximate && snapshot.approximatePaths == ["dir/b.txt"], "\(snapshot)")
            #expect(snapshot.approximateReasons == ["dir/b.txt": [.laterEvent]], "\(snapshot)")
            try await watcher.flush(folder: folder.id)
            #expect(try await fixture.journal.history(of: "dir/b.txt").last.map { $0.kind == .deleted && $0.snapshotID > snapshot.id } == true)
            await watcher.stop()

            try await fixture.restore(folder.id, to: .snapshot(snapshot.id))
            #expect(try contents(fixture.path("dir/a.txt")) == "a2")
            #expect(try contents(fixture.path("dir/b.txt")) == "b1")  // the deletion after the marker is not in it
        }
    }

    @Test("a folder replaced by a file before a checkpoint's marker, whose copy's own clone event arrives after it: the folder's deletions are in the checkpoint, which is complete",
          .safety("M80"))
    func folderReplacedBeforeTheMarker() async throws {
        let gate = CloneGate("dir", armed: false)
        let late = Locked<(@Sendable () -> Void)?>(nil)
        let hooks = StoreTestHooks(cloneError: { path in gate.pass(path); return nil },
                                   afterCopy: { _ in late.value?(); late.value = nil })
        try await StoreFixture.with(hooks: hooks, files: ["dir/a.txt": "a", "dir/b.txt": "b"]) { fixture in
            let source = ScriptedEventSource()
            let watcher = Watcher(store: fixture.store, source: source, timing: Self.eagerTiming)
            let (folder, _) = try await watcher.watch(fixture.watched)
            gate.arm()

            try removeTree(fixture.path("dir"))
            try fixture.write("dir", "now a file")
            source.send([.itemRemoved, .itemCreated, .itemIsFile, .itemIsDir], folder: folder.path, ["dir", "dir/a.txt", "dir/b.txt"])
            try await gate.waitUntilEntered()
            let checkpoint = Task {
                try await watcher.checkpoint(folder: folder.id, label: "before", sessionID: "s", agent: "claude-code",
                                             markerWait: HookTiming.markerWait, deadline: HookTiming.checkpointDeadline)
            }
            try await Task.sleep(for: .milliseconds(200))  // its marker has come
            // As FSEvents reports our own clone of the new file: an event on "dir" after the marker.
            late.value = { source.send([FileEventFlags(rawValue: 0x0040_0000) /* ItemCloned */, .itemIsFile], folder: folder.path, ["dir"]) }
            gate.release()
            let snapshot = try await checkpoint.value
            #expect(!snapshot.approximate, "\(snapshot)")
            await watcher.stop()

            try fixture.write("dir", "later")
            try await fixture.restore(folder.id, to: .snapshot(snapshot.id))
            #expect(try contents(fixture.path("dir")) == "now a file")
        }
    }

    @Test("a folder renamed away after a checkpoint's marker, found gone by a running capture before its event arrives: neither it nor anything in it is deleted in the checkpoint",
          .safety("M80"))
    func folderRenamedAfterTheMarker() async throws {
        let gate = CloneGate("0.txt", armed: false)
        let late = Locked<(@Sendable () -> Void)?>(nil)
        let hooks = StoreTestHooks(cloneError: { path in gate.pass(path); return nil },
                                   afterCopy: { _ in late.value?(); late.value = nil })
        try await StoreFixture.with(hooks: hooks, files: ["dir/a.txt": "a", "0.txt": "x1"]) { fixture in
            let source = ScriptedEventSource()
            let watcher = Watcher(store: fixture.store, source: source, timing: Self.eagerTiming)
            let (folder, _) = try await watcher.watch(fixture.watched)
            gate.arm()

            try fixture.write("0.txt", "x2")
            // The capture covers the whole folder; it copies 0.txt, then walks dir (by then gone).
            source.send([.mustScanSubDirs], folder: folder.path, [""])
            try await gate.waitUntilEntered()
            let checkpoint = Task {
                try await watcher.checkpoint(folder: folder.id, label: "before", sessionID: "s", agent: "claude-code",
                                             markerWait: HookTiming.markerWait, deadline: HookTiming.checkpointDeadline)
            }
            try await Task.sleep(for: .milliseconds(200))  // its marker has come
            guard rename(fixture.path("dir"), fixture.path("moved")) == 0 else { throw POSIXError(.EIO) }
            // Its events (on the folder only, as for a rename) arrive once the copy is done.
            late.value = { source.send([.itemRenamed, .itemIsDir], folder: folder.path, ["dir", "moved"]) }
            gate.release()
            let snapshot = try await checkpoint.value
            // Both ends of the rename are after the marker: listed, shown as they were before.
            #expect(snapshot.approximate && snapshot.approximatePaths == ["dir", "moved"], "\(snapshot)")
            #expect(Set(snapshot.approximateReasons.keys) == ["dir", "moved"], "\(snapshot)")
            #expect(!snapshot.approximateReasons.values.joined().contains(.markerTimeout), "\(snapshot)")
            try await watcher.flush(folder: folder.id)
            await watcher.stop()

            try await fixture.restore(folder.id, to: .snapshot(snapshot.id))
            #expect(!FileManager.default.fileExists(atPath: fixture.path("moved")))
            #expect(try contents(fixture.path("0.txt")) == "x2")
            #expect(try contents(fixture.path("dir/a.txt")) == "a")
        }
    }

    @Test("a capture that fails keeps its changes and is retried until it succeeds", .safety("M18"))
    func retry() async throws {
        let failing = Switch()
        // EXDEV from cloning fails the capture (a copy is a clone or nothing).
        let hooks = StoreTestHooks(cloneError: { _ in failing.isOn ? EXDEV : nil })
        try await StoreFixture.with(hooks: hooks) { fixture in
            let source = ScriptedEventSource()
            let watcher = Watcher(store: fixture.store, source: source, timing: fastTiming)
            let (folder, _) = try await watcher.watch(fixture.watched)
            failing.isOn = true
            try fixture.write("later.txt", "x")
            source.send([.itemCreated, .itemIsFile], folder: folder.path, ["later.txt"])
            await #expect(throws: WatchFailure.self) { try await watcher.flush(folder: folder.id) }
            if case .failing = await watcher.status(of: folder.id)?.state {} else { Issue.record("not failing") }
            #expect(try await fixture.journal.history(of: "later.txt").isEmpty)
            failing.isOn = false
            try await waitUntil("retried") { try await fixture.journal.history(of: "later.txt").count == 1 }
            try await waitUntil("watching again") { await watcher.status(of: folder.id)?.state == .watching }
            await watcher.stop()
        }
    }
}

// MARK: - Real FSEvents

@Suite("Watcher with FSEvents", .temporaryAPFSVolume(sizeMegabytes: 300), .timeLimit(.minutes(5)))
struct FSEventsWatcherTests {
    @Test("creates, edits, deletes, renames, a folder rename and a case-only rename end up exactly as on disk")
    func everyday() async throws {
        try await StoreFixture.with(files: ["edit.txt": "v1", "gone.txt": "x", "old.txt": "o", "readme.md": "r"]) { fixture in
            for index in 0..<200 { try fixture.write("lib/f\(index).txt", "\(index)") }
            let watcher = Watcher(store: fixture.store, timing: fastTiming)
            let (folder, _) = try await watcher.watch(fixture.watched)
            try fixture.write("new.txt", "n")
            try append(fixture.path("edit.txt"), " v2")
            try remove(fixture.path("gone.txt"))
            try move(fixture.path("old.txt"), fixture.path("renamed.txt"))
            try move(fixture.path("lib"), fixture.path("vendor"))
            try move(fixture.path("readme.md"), fixture.path("README.md"))
            try await watcher.flush(folder: folder.id)
            try await waitUntil("vendor recorded") { try await fixture.journal.history(of: "vendor/f3.txt").count == 1 }
            #expect(try await fixture.journal.history(of: "renamed.txt").last?.movedFrom == "old.txt")
            #expect(try await fixture.journal.history(of: "vendor/f3.txt").last?.movedFrom == "lib/f3.txt")
            try await fixture.expectHistoryMatchesDisk(folder.id)
            await watcher.stop()
        }
    }

    @Test("an editor save is a new version; 1,000 rapid writes settle into a few snapshots with the final content")
    func savesAndChurn() async throws {
        try await StoreFixture.with(files: ["notes.md": "v1"]) { fixture in
            let watcher = Watcher(store: fixture.store, timing: fastTiming)
            let (folder, _) = try await watcher.watch(fixture.watched)
            let before = try await fixture.journal.allSnapshots().count
            try fixture.write("notes.md.tmp", "v2")
            try move(fixture.path("notes.md.tmp"), fixture.path("notes.md"))
            let log = fixture.path("app.log")
            try await offPool {
                for line in 0..<1_000 {
                    let fd = open(log, O_WRONLY | O_CREAT | O_APPEND, 0o644)
                    let bytes = Array("line \(line)\n".utf8)
                    _ = Darwin.write(fd, bytes, bytes.count)
                    close(fd)
                }
            }
            // Not flushed: the watcher records on its own once events settle.
            try await waitUntil("final log recorded") {
                guard let entry = try await fixture.journal.history(of: "app.log").last, let stored = entry.storedPath else { return false }
                return (try? String(contentsOfFile: fixture.layout.path(of: stored), encoding: .utf8))?.hasSuffix("line 999\n") == true
            }
            let snapshots = try await fixture.journal.allSnapshots().count - before
            #expect(snapshots >= 1 && snapshots <= 20, "\(snapshots) snapshots")
            #expect(try await fixture.journal.history(of: "notes.md").last?.movedFrom == nil)
            try await fixture.expectHistoryMatchesDisk(folder.id)
            await watcher.stop()
        }
    }

    @Test("no feedback loop: one edit makes exactly one snapshot, and the events of our own clones record nothing more", .safety("R9", "M10"))
    func noFeedbackLoop() async throws {
        try await StoreFixture.with(files: ["a.txt": "v1", "b.txt": "b"]) { fixture in
            let watcher = Watcher(store: fixture.store, timing: fastTiming)
            let (folder, _) = try await watcher.watch(fixture.watched)
            // A disk image has no volume UUID, so the new folder is rescanned once after its baseline
            // (changes made during the baseline cannot be replayed). `flush` waits for it.
            try await watcher.flush(folder: folder.id)
            // The baseline's clones produce events on the watched files; let them be absorbed too.
            try await waitForQuiet(fixture.journal, watcher, folder.id)
            let before = try await fixture.journal.allSnapshots().count
            let statusBefore = try #require(await watcher.status(of: folder.id))
            let capturesBefore = statusBefore.captures
            #expect(statusBefore.fullRescans == 1)

            try append(fixture.path("a.txt"), " v2")
            try await waitUntil("edit recorded") { try await fixture.journal.history(of: "a.txt").count == 2 }
            #expect(try await fixture.journal.allSnapshots().count == before + 1)

            // Over the next 5 s the clone of a.txt produces its own event; the capture it causes finds
            // nothing changed and records nothing.
            try await Task.sleep(for: .seconds(5))
            try await watcher.flush(folder: folder.id)  // anything still pending is recorded now
            let snapshots = try await fixture.journal.allSnapshots()
            #expect(snapshots.count == before + 1, "\(snapshots.dropFirst(before).map(\.trigger))")
            #expect(try await fixture.journal.history(of: "a.txt").count == 2)
            #expect(try await fixture.journal.history(of: "b.txt").count == 1)
            let status = try #require(await watcher.status(of: folder.id))
            #expect(status.state == .watching, "\(status.state)")
            #expect(status.fullRescans == statusBefore.fullRescans, "\(status.fullRescans) full rescans")
            // Bounded: the edit's capture plus at most a few absorbing ones, never a loop.
            #expect(status.captures - capturesBefore <= 3, "\(status.captures - capturesBefore) captures")
            #expect(try await fixture.journal.pendingSnapshots().isEmpty)
            try await fixture.expectHistoryMatchesDisk(folder.id)
            await watcher.stop()
        }
    }

    /// Waits until the watcher has nothing pending and its capture count stayed the same for 1 s.
    private func waitForQuiet(_ journal: Journal, _ watcher: Watcher, _ folder: FolderID) async throws {
        var last = -1
        var stableSince = ContinuousClock.now
        try await waitUntil("watcher quiet") {
            let captures = await watcher.status(of: folder)?.captures ?? -1
            if captures != last {
                last = captures
                stableSince = .now
            }
            return ContinuousClock.now - stableSince >= .seconds(1)
        }
    }

    @Test("on a volume without FSEvents history (a disk image), a restart rescans and finds changes made while stopped", .safety("M16"))
    func noHistoryVolume() async throws {
        try await StoreFixture.with(files: ["a.txt": "a"]) { fixture in
            let first = Watcher(store: fixture.store, timing: fastTiming)
            let (folder, _) = try await first.watch(fixture.watched)
            #expect(FSEventsSource().deviceUUID(of: fixture.watched) == nil)
            await first.stop()
            try fixture.write("while-stopped.txt", "x")
            try remove(fixture.path("a.txt"))
            let second = Watcher(store: fixture.store, timing: fastTiming)
            try await second.start()
            try await second.flush(folder: folder.id)
            #expect(await second.status(of: folder.id)?.fullRescans == 1)
            try await fixture.expectHistoryMatchesDisk(folder.id)
            await second.stop()
        }
    }
}

// MARK: - Startup volume (where FSEvents keeps history)

/// The engine and a watched folder in a temporary directory on the startup volume: FSEvents keeps
/// history there (it does not on disk images), so replay after a restart can be tested for real.
struct StartupVolumeFixture {
    let directory: URL
    let locations: EngineLocations
    let watched: String

    init() throws {
        let base = URL(fileURLWithPath: canonicalTemporaryDirectory(), isDirectory: true)
        directory = base.appendingPathComponent("agentundo-startup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        locations = EngineLocations(root: directory.appendingPathComponent("data", isDirectory: true))
        try FileManager.default.createDirectory(at: locations.root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        watched = directory.appendingPathComponent("watched").path
        try FileManager.default.createDirectory(atPath: watched, withIntermediateDirectories: false)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func write(_ relative: String, _ contents: String) throws {
        let fd = open(watched + "/" + relative, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let bytes = Array(contents.utf8)
        guard Darwin.write(fd, bytes, bytes.count) == bytes.count else { throw POSIXError(.EIO) }
    }
}

func canonicalTemporaryDirectory() -> String {
    guard let resolved = realpath(FileManager.default.temporaryDirectory.path, nil) else {
        return FileManager.default.temporaryDirectory.path
    }
    defer { free(resolved) }
    return String(cString: resolved)
}

@Suite("Watcher resuming from FSEvents history", .exclusiveTestWork, .timeLimit(.minutes(5)))
struct FSEventsResumeTests {
    @Test("after a clean stop, changes made while stopped are replayed by FSEvents, not found by a rescan", .safety("M15"))
    func replayAfterCleanStop() async throws {
        let fixture = try StartupVolumeFixture()
        defer { fixture.remove() }
        try fixture.write("a.txt", "a")
        try fixture.write("b.txt", "b")
        let clock = TestWallClock()
        do {
            let journal = try await HistoryStartup.open(locations: fixture.locations, clock: clock).journal
            let store = try await SnapshotStore.open(journal: journal, locations: fixture.locations)
            try await journal.beginRun()
            let watcher = Watcher(store: store, timing: fastTiming)
            _ = try await watcher.watch(fixture.watched)
            await watcher.stop()
            try await journal.endRun()
            try await journal.close()
        }
        try await offPool { [fixture] in
            try fixture.write("while-stopped.txt", "x")
            try UndoKitIntegrationTests.remove(fixture.watched + "/b.txt")
            try move(fixture.watched + "/a.txt", fixture.watched + "/a-renamed.txt")
        }
        clock.advance(by: 600)

        let journal = try await HistoryStartup.open(locations: fixture.locations, clock: clock).journal
        let store = try await SnapshotStore.open(journal: journal, locations: fixture.locations)
        let gap = try #require(try await journal.beginRun())
        #expect(gap.kind == .stopped)
        // FSEvents replays only what it has written to its log; the last changes before the restart
        // can arrive just after HistoryDone, as live events. The production quiet time (1.5 s) keeps
        // them in the replayed batch; the test's 150 ms would not, reliably.
        let watcher = Watcher(store: store, timing: WatchTiming(quiet: .seconds(1), maximumDelay: .seconds(5)))
        try await watcher.start()
        let folder = try #require(try await journal.folders().first)
        // Not flushed: at a real start, nothing forces recording before events settle. (FSEvents
        // may deliver the newest of the stopped-time changes after HistoryDone, as live events; the
        // settle time and the rename hold keep them in the same batch as the replayed ones.)
        try await waitUntil("replay recorded") {
            let created = try await journal.history(of: "while-stopped.txt"), renamed = try await journal.history(of: "a-renamed.txt")
            return !created.isEmpty && !renamed.isEmpty
        }
        let after = try await journal.allSnapshots().dropFirst()  // after the baseline
        #expect(after.count == 1, "\(after.map(\.trigger))")
        let status = try #require(await watcher.status(of: folder.id))
        #expect(status.resumes == 1 && status.fullRescans == 0)
        #expect(try await journal.history(of: "while-stopped.txt").count == 1)
        #expect(try await journal.history(of: "a-renamed.txt").last?.movedFrom == "a.txt")
        #expect(try await journal.allSnapshots().last?.trigger == .rescan)
        try await expectHistoryMatchesDisk(journal: journal, folder: folder.id, watched: fixture.watched,
                                           layout: StoreLayout(root: fixture.locations.storeRoot))
        await watcher.stop()
        try await journal.close()
    }
}
