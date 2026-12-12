import Darwin
import Foundation
import Testing
@testable import UndoKit
import UndoTestSupport

@Suite("Restore killed with SIGKILL", .temporaryAPFSVolume, .timeLimit(.minutes(5)))
struct RestoreKillTests {
    /// The order of changes is: a.txt, b.txt (created), dir/c.txt, k (folder swapped for a file),
    /// then the deletions new.txt, newdir/x.txt, newdir. Step 4 stops right after the swap, with
    /// the old folder still under its temporary name.
    @Test("an agent killed mid-restore never leaves missing a path that exists both before and at the target; the next start cleans up and the undo works", .safety("M49", "R3"),
          arguments: ["before-snapshot", "step-1", "step-4", "step-6", "before-record"])
    func killedMidRestore(_ stop: String) async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try volume.makeScratchDirectory(named: "watched").path
        func write(_ relative: String, _ text: String) throws {
            let path = watched + "/" + relative
            let parent = (path as NSString).deletingLastPathComponent
            guard mkdir(parent, 0o755) == 0 || errno == EEXIST else { throw POSIXError(.EIO) }
            try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        }

        // The target state, then the current one, both recorded.
        try write("a.txt", "a1")
        try write("b.txt", "b1")
        try write("dir/c.txt", "c1")
        try write("k", "k was a file")
        var startup = try await HistoryStartup.open(locations: locations, clock: SystemWallClock())
        var store = try await SnapshotStore.open(journal: startup.journal, locations: locations)
        let (folder, baseline) = try await store.watch(watched)
        let target = try #require(baseline.snapshot)
        let targetTree = try rawTree(watched)
        try write("a.txt", "a2")
        try remove(watched + "/b.txt")
        try write("dir/c.txt", "c2")
        try remove(watched + "/k")
        try write("k/in.txt", "k is a folder")
        try write("new.txt", "new")
        try write("newdir/x.txt", "x")
        _ = try await store.rescan(folder: folder.id, eventID: nil, deviceUUID: nil)
        let beforeTree = try rawTree(watched)
        try await startup.journal.close()

        try await runAndKill([locations.root.path, watched, "restore:\(target.id):\(stop)"])

        // Right after the kill: every path present both before and at the target is there, with its
        // before or its target version.
        let killed = try rawTree(watched)
        for (path, version) in targetTree where beforeTree[path] != nil {
            let now = killed[path]
            #expect(now != nil, "\(path) missing after the kill at \(stop)")
            if version.hasPrefix("file:") && beforeTree[path]!.hasPrefix("file:") {
                #expect(now == version || now == beforeTree[path], "\(path) is neither version")
            }
        }

        if stop == "step-4" {
            #expect(killed.keys.contains { $0.hasPrefix(IgnoreRules.restoreTemporaryPrefix) }, "the old folder is under its temporary name")
        }

        // The next start: temporary items removed, the restore reported, nothing left pending.
        startup = try await HistoryStartup.open(locations: locations, clock: SystemWallClock())
        store = try await SnapshotStore.open(journal: startup.journal, locations: locations)
        let interrupted = try await store.finishInterruptedRestores()
        #expect(interrupted.count == 1)
        #expect(try await startup.journal.pendingRestoreCount() == 0)
        #expect(try await startup.journal.alerts(.restoreInterrupted).count == 1)
        let leftovers = try rawTree(watched).keys.filter { $0.contains(IgnoreRules.restoreTemporaryPrefix) }
        #expect(leftovers.isEmpty, "\(leftovers)")
        #expect(try await startup.journal.snapshots(.restore).isEmpty)

        // Undo: restoring the "before restore" snapshot brings back the state before the restore.
        let before = try #require(interrupted.first?.beforeSnapshotID)
        let plan = try await store.planRestore(folder: folder.id, scope: .folder, at: .snapshot(before), tier: .pro)
        let report = try await store.restore(plan, confirmation: RestoreConfirmation(
            planHash: plan.hash, allowDeletes: true, unlockLocked: false, initiator: .cliTerminal), tier: .pro)
        #expect(report.isComplete, "\(report.notRestored)")
        #expect(try rawTree(watched) == beforeTree)
        try await startup.journal.close()
    }
}
