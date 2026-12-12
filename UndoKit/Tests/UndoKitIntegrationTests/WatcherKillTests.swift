import Darwin
import Foundation
import Synchronization
import Testing
@testable import UndoKit
import UndoTestSupport

@Suite("Agent killed with SIGKILL while watching", .exclusiveTestWork, .timeLimit(.minutes(5)))
struct WatcherKillTests {
    @Test("a killed agent leaves a crashed gap from its last heartbeat to the next start", .safety("M21"))
    func crashedGap() async throws {
        let fixture = try StartupVolumeFixture()
        defer { fixture.remove() }
        let before = Date()
        try await runAndKill([fixture.locations.root.path, fixture.watched, "heartbeat"])
        let after = Date()

        let journal = try await HistoryStartup.open(locations: fixture.locations, clock: SystemWallClock()).journal
        let gap = try #require(try await journal.beginRun())
        #expect(gap.kind == .crashed)
        #expect(gap.startedAt >= before.addingTimeInterval(-1) && gap.startedAt <= after)
        #expect(gap.endedAt >= after.addingTimeInterval(-1))
        try await journal.close()
    }

    @Test("changes seen but not recorded when the agent was killed are recorded once after restart", .safety("M17"))
    func killedBeforeCapture() async throws {
        let fixture = try StartupVolumeFixture()
        defer { fixture.remove() }
        try fixture.write("old.txt", "old")
        try fixture.write("edit.txt", "v1")
        try fixture.write("gone.txt", "gone")
        let watched = fixture.watched

        try await runAndKill([fixture.locations.root.path, watched, "capture:new"], whenReady: ("WATCHING", {
            try fixture.write("new.txt", "new")
            try append(watched + "/edit.txt", " v2")
            try remove(watched + "/gone.txt")
            try move(watched + "/old.txt", watched + "/renamed.txt")
        }))

        let startup = try await HistoryStartup.open(locations: fixture.locations, clock: SystemWallClock())
        let journal = startup.journal
        #expect(try await journal.beginRun()?.kind == .crashed)
        #expect(try await journal.pendingSnapshots().isEmpty)
        let store = try await SnapshotStore.open(journal: journal, locations: fixture.locations)
        let watcher = Watcher(store: store, timing: WatchTiming(quiet: .seconds(1), maximumDelay: .seconds(5)))
        let errors = Mutex<[String]>([])
        await watcher.setFailureHandler { error in errors.withLock { $0.append(String(describing: error)) } }
        try await watcher.start()
        let folder = try #require(try await journal.folders().first)
        do {
            try await waitUntil("changes recorded") {
                let created = try await journal.history(of: "new.txt"), renamed = try await journal.history(of: "renamed.txt")
                return !created.isEmpty && !renamed.isEmpty
            }
        } catch {
            // What the restarted watcher did, so a failure says why.
            let snapshots = try await journal.allSnapshots().map { "\($0.id) \($0.trigger.rawValue)" }
            let current = FSEventsGetCurrentEventId()
            Issue.record("""
                status \(String(describing: await watcher.status(of: folder.id))), errors \(errors.withLock { $0 }), saved event ID \(folder.lastEventID.map(String.init) ?? "none"), \
                current \(current), snapshots \(snapshots), \
                histories \(try await ["new.txt", "renamed.txt", "edit.txt", "gone.txt", "old.txt"].asyncMap { "\($0): \(try await journal.history(of: $0).count)" })
                """)
            throw error
        }
        try await watcher.flush(folder: folder.id)
        for path in ["new.txt", "renamed.txt", "gone.txt", "old.txt"] {
            #expect(try await journal.history(of: path).count == (["new.txt", "renamed.txt"].contains(path) ? 1 : 2), "\(path)")
        }
        #expect(try await journal.history(of: "edit.txt").count == 2)
        #expect(await watcher.status(of: folder.id)?.resumes == 1)
        try await expectHistoryMatchesDisk(journal: journal, folder: folder.id, watched: watched,
                                           layout: StoreLayout(root: fixture.locations.storeRoot))
        await watcher.stop()
        try await journal.close()
    }
}

private extension Array {
    func asyncMap<T>(_ transform: (Element) async throws -> T) async rethrows -> [T] {
        var result: [T] = []
        for element in self { result.append(try await transform(element)) }
        return result
    }
}
