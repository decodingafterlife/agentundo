import Darwin
import Foundation
import Testing
@testable import UndoKit
import UndoTestSupport

private let day: TimeInterval = 86_400

extension StoreFixture {
    /// The store path of `path`'s copy in the entry recorded at or before `snapshot`.
    func copyOf(_ path: String, folder: FolderID, at snapshot: SnapshotID) async throws -> String {
        let entry = try #require(try await journal.entry(path, folder: folder, at: snapshot))
        return try copyPath(entry)
    }

    func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    /// Every copy the history refers to is in the store, of its kind and size.
    func expectEveryCopyPresent(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let check = try await journal.checkCopies(layout)
        #expect(check.missing.isEmpty && check.damaged.isEmpty && check.unchecked == 0,
                "missing \(check.missing), damaged \(check.damaged), unchecked \(check.unchecked)", sourceLocation: sourceLocation)
    }
}

@Suite("Cleanup", .temporaryAPFSVolume(sizeMegabytes: 300), .timeLimit(.minutes(5)))
struct CleanupTests {
    @Test("Rule 2: after 31 days on Pro, old copies are gone, the latest copy of every file is kept and restorable", .safety("R2", "M23"))
    func rule2_proAfter31Days() async throws {
        try await StoreFixture.with(files: ["a.txt": "a1", "b.txt": "b1", "keep.txt": "k"]) { fixture in
            let (folder, baseline) = try await fixture.store.watch(fixture.watched)
            let first = try #require(baseline.snapshot)
            let oldA = try await fixture.copyOf("a.txt", folder: folder.id, at: first.id)
            let oldB = try await fixture.copyOf("b.txt", folder: folder.id, at: first.id)
            let keep = try await fixture.copyOf("keep.txt", folder: folder.id, at: first.id)
            fixture.clock.advance(by: day)
            try fixture.write("a.txt", "a2")
            try remove(fixture.path("b.txt"))
            try await fixture.captureAll(folder.id)

            fixture.clock.advance(by: 31 * day)
            let report = try await fixture.store.cleanup(license: .confirmed(.pro))
            #expect(report.tier == .pro)
            #expect(report.deletedCopies >= 2)
            #expect(!fixture.exists(oldA) && !fixture.exists(oldB))
            #expect(fixture.exists(keep))  // unchanged for 32 days: still the latest copy
            #expect(try await fixture.journal.pendingDeletions().isEmpty)
            #expect(report.copies.missing.isEmpty && report.copies.damaged.isEmpty)
            try await fixture.expectEveryCopyPresent()
            try await fixture.expectHistoryMatchesDisk(folder.id)

            // The current state is still restorable, byte for byte.
            try fixture.write("a.txt", "changed again")
            try fixture.write("keep.txt", "changed")
            fixture.clock.advance(by: 60)
            try await fixture.captureAll(folder.id)
            let report2 = try await fixture.restore(folder.id, to: .time(fixture.clock.now().addingTimeInterval(-30)))
            #expect(report2.isComplete, "\(report2.notRestored)")
            #expect(try contents(fixture.path("a.txt")) == "a2")
            #expect(try contents(fixture.path("keep.txt")) == "k")
        }
    }

    @Test("no license key is confirmed Free (7 days); a key that cannot be verified keeps the Pro window (30 days)", .safety("M24"))
    func licenseWindows() async throws {
        try await StoreFixture.with(files: ["a.txt": "a1"]) { fixture in
            let (folder, baseline) = try await fixture.store.watch(fixture.watched)
            let a1 = try await fixture.copyOf("a.txt", folder: folder.id, at: try #require(baseline.snapshot).id)
            fixture.clock.advance(by: 2 * day)
            try fixture.write("a.txt", "a2")
            try await fixture.captureAll(folder.id)
            fixture.clock.advance(by: 8 * day)  // a1 was replaced 8 days ago

            let unverified = try await fixture.store.cleanup(license: .unverified)
            #expect(unverified.tier == .pro)
            #expect(unverified.removedEntries == 0)
            #expect(fixture.exists(a1))

            let noKey = try await fixture.store.cleanup(license: .noKey)
            #expect(noKey.tier == .free)
            #expect(noKey.removedEntries >= 1)
            #expect(!fixture.exists(a1))
            try await fixture.expectEveryCopyPresent()
        }
    }

    @Test("a file unchanged for 60 days and deleted yesterday is still restorable after cleanup (Free and Pro)", .safety("M31"),
          arguments: [LicenseStatus.noKey, .confirmed(.pro)])
    func longUnchangedThenDeleted(_ license: LicenseStatus) async throws {
        try await StoreFixture.with(files: ["old.txt": "sixty days old"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            fixture.clock.advance(by: 59 * day)
            let beforeDeletion = fixture.clock.now()
            fixture.clock.advance(by: 60)
            try remove(fixture.path("old.txt"))
            try await fixture.captureAll(folder.id)
            fixture.clock.advance(by: day)
            _ = try await fixture.store.cleanup(license: license)
            let tier = license.retentionTier
            let plan = try await fixture.store.planRestore(folder: folder.id, scope: .paths(["old.txt"]),
                                                           at: .time(beforeDeletion), tier: tier)
            let report = try await fixture.store.restore(plan, confirmation: RestoreConfirmation(
                planHash: plan.hash, allowDeletes: false, unlockLocked: false, initiator: .cliTerminal), tier: tier)
            #expect(report.isComplete)
            #expect(try contents(fixture.path("old.txt")) == "sixty days old")
        }
    }

    @Test("a renamed folder's files stay restorable after the old path's history is pruned", .safety("M32"))
    func renamedFolder() async throws {
        try await StoreFixture.with(files: ["src/a.c": "a", "src/b.c": "b"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            fixture.clock.advance(by: day)
            try move(fixture.path("src"), fixture.path("lib"))
            try await fixture.captureAll(folder.id)
            fixture.clock.advance(by: 40 * day)
            let report = try await fixture.store.cleanup(license: .confirmed(.pro))
            #expect(report.removedEntries > 0)
            try await fixture.expectEveryCopyPresent()
            let target = fixture.markTarget()  // after the cleanup, before the next changes
            try remove(fixture.path("lib/a.c"))
            try fixture.write("lib/b.c", "changed")
            try await fixture.captureAll(folder.id)
            let restored = try await fixture.restore(folder.id, .paths(["lib"]), to: .time(target))
            #expect(restored.isComplete, "\(restored.notRestored)")
            #expect(try contents(fixture.path("lib/a.c")) == "a")
            #expect(try contents(fixture.path("lib/b.c")) == "b")
        }
    }

    @Test("a copy a previewed restore needs is pruned before confirmation: the restore refuses (plan changed) and nothing changes", .safety("M25"))
    func previewedRestorePruned() async throws {
        try await StoreFixture.with(files: ["a.txt": "a1"]) { fixture in
            let (folder, baseline) = try await fixture.store.watch(fixture.watched)
            let a1 = try await fixture.copyOf("a.txt", folder: folder.id, at: try #require(baseline.snapshot).id)
            fixture.clock.advance(by: day / 2)
            let target = fixture.clock.now()
            fixture.clock.advance(by: day / 2)
            try fixture.write("a.txt", "a2")
            try await fixture.captureAll(folder.id)
            fixture.clock.advance(by: 29 * day)

            let plan = try await fixture.plan(folder.id, to: .time(target))
            #expect(plan.actions.map(\.path) == ["a.txt"])
            fixture.clock.advance(by: 2 * day)  // the user waits; the daily cleanup runs
            _ = try await fixture.store.cleanup(license: .confirmed(.pro))
            #expect(!fixture.exists(a1))

            let disk = try statTree(fixture.watched)
            let snapshots = try await fixture.journal.allSnapshots()
            await #expect(throws: RestoreProblem.planChanged) {
                try await fixture.store.restore(plan, confirmation: RestoreConfirmation(
                    planHash: plan.hash, allowDeletes: true, unlockLocked: false, initiator: .app), tier: .pro)
            }
            #expect(RestoreProblem.planChanged.description.contains("review"))
            #expect(try statTree(fixture.watched) == disk)
            #expect(try await fixture.journal.allSnapshots() == snapshots)
            #expect(try await fixture.journal.pendingRestoreCount() == 0)
        }
    }

    @Test("a restore and a cleanup started together run one after the other, and both succeed", .safety("M26"))
    func restoreDuringCleanup() async throws {
        try await StoreFixture.with(files: ["a.txt": "a1", "b.txt": "b1"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            fixture.clock.advance(by: day)
            try fixture.write("b.txt", "b2")
            try await fixture.captureAll(folder.id)
            fixture.clock.advance(by: 20 * day)
            let target = fixture.markTarget()
            try fixture.write("a.txt", "a2")
            try await fixture.captureAll(folder.id)
            fixture.clock.advance(by: 15 * day)  // b1 is now prunable; the target time is not

            let plan = try await fixture.plan(folder.id, to: .time(target))
            async let cleanup = fixture.store.cleanup(license: .confirmed(.pro))
            async let restore = fixture.store.restore(plan, confirmation: RestoreConfirmation(
                planHash: plan.hash, allowDeletes: true, unlockLocked: false, initiator: .app), tier: .pro)
            let (cleaned, restored) = try await (cleanup, restore)
            #expect(cleaned.removedEntries > 0)
            #expect(restored.isComplete)
            #expect(try contents(fixture.path("a.txt")) == "a1")
            try await fixture.expectEveryCopyPresent()
        }
    }

    @Test("the copy check flags missing and damaged copies, leaves copies in unreadable store folders unjudged, and raises the alert", .safety("M27", "R6"))
    func copyCheck() async throws {
        try await StoreFixture.with(files: ["a.txt": "aaaa", "b.txt": "bbbb", "c.txt": "cccc", "sub/d.txt": "dddd"]) { fixture in
            let (folder, baseline) = try await fixture.store.watch(fixture.watched)
            let snapshot = try #require(baseline.snapshot).id
            try remove(try await fixture.copyOf("a.txt", folder: folder.id, at: snapshot))
            let damaged = try await fixture.copyOf("b.txt", folder: folder.id, at: snapshot)
            #expect(truncate(damaged, 1) == 0)
            let sub = try await fixture.copyOf("sub", folder: folder.id, at: snapshot)
            #expect(chmod(sub, 0o000) == 0)
            defer { chmod(sub, 0o755) }

            let storedA = try await fixture.storedPath("a.txt", folder: folder.id, at: snapshot)
            let storedB = try await fixture.storedPath("b.txt", folder: folder.id, at: snapshot)
            let report = try await fixture.store.cleanup(license: .noKey)
            #expect(report.copies.missing == [storedA])
            #expect(report.copies.damaged == [storedB])
            #expect(report.copies.unchecked == 1)
            #expect(report.copies.marked == 2)
            #expect(try await fixture.journal.history(of: "a.txt").last?.issue == .missingCopy)
            #expect(try await fixture.journal.history(of: "b.txt").last?.issue == .missingCopy)
            #expect(try await fixture.journal.history(of: "c.txt").last?.issue == nil)
            #expect(try await fixture.journal.history(of: "sub/d.txt").last?.issue == nil)
            let alert = try #require(try await fixture.journal.alerts(.missingCopies).first)
            #expect(alert.details["damaged"] as? Int64 == 1)
        }
    }

    @Test("the scheduler on the real engine: cleanup, a backup and maintenance.json; under 2 GB free the disk_low alert, even when nothing is freed", .safety("M29", "R6"))
    func scheduledOnEngine() async throws {
        try await StoreFixture.with(files: ["a.txt": "a"]) { fixture in
            _ = try await fixture.store.watch(fixture.watched)
            let engine = EngineMaintenance(store: fixture.store)
            #expect(try await engine.freeSpace() > 0)
            let low = LowSpace(engine: engine)
            let scheduler = MaintenanceScheduler(
                work: low, clock: fixture.clock, stateURL: MaintenanceScheduler.stateURL(in: fixture.locations),
                license: { .noKey }, lastActivity: { nil })
            let tick = try await scheduler.tick()
            #expect(tick.integrity == ["ok"])
            #expect(tick.diskLow)
            #expect(tick.cleanup?.removedEntries == 0)
            #expect(tick.backedUp)
            #expect(try HistoryBackups.list(in: fixture.locations.backupsDirectory).count == 1)
            #expect(fixture.exists(MaintenanceScheduler.stateURL(in: fixture.locations).path))
            let alert = try #require(try await fixture.journal.alerts(.diskLow).first)
            #expect(alert.details["free_bytes"] as? Int64 == LowSpace.free)
        }
    }
}

/// The engine's maintenance with the free space reported as 1 GB.
private struct LowSpace: MaintenanceWork {
    static let free: Int64 = 1_024 * 1_024 * 1_024
    let engine: EngineMaintenance
    func cleanup(license: LicenseStatus) async throws -> CleanupReport { try await engine.cleanup(license: license) }
    func newestBackup() async throws -> Date? { try await engine.newestBackup() }
    func makeBackup() async throws { try await engine.makeBackup() }
    func integrityCheck() async throws -> [String] { try await engine.integrityCheck() }
    func freeSpace() async throws -> Int64 { Self.free }
    func raiseDiskLow(freeBytes: Int64) async throws { try await engine.raiseDiskLow(freeBytes: freeBytes) }
}

extension StoreFixture {
    /// The store-relative path of `path`'s copy in a snapshot.
    func storedPath(_ path: String, folder: FolderID, at snapshot: SnapshotID) async throws -> String {
        try #require(try await journal.entry(path, folder: folder, at: snapshot)?.storedPath)
    }
}

@Suite("Cleanup killed with SIGKILL", .temporaryAPFSVolume, .timeLimit(.minutes(5)))
struct CleanupKillTests {
    @Test("an agent killed after pruning, before deleting copies: the next start deletes them and keeps every latest copy", .safety("M28", "R2"))
    func killedAfterPrune() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try volume.makeScratchDirectory(named: "watched").path
        try Data("a1".utf8).write(to: URL(fileURLWithPath: watched + "/a.txt"))
        try Data("k".utf8).write(to: URL(fileURLWithPath: watched + "/keep.txt"))
        let clock = TestWallClock()
        var journal = try await HistoryStartup.open(locations: locations, clock: clock).journal
        var store = try await SnapshotStore.open(journal: journal, locations: locations)
        let (folder, baseline) = try await store.watch(watched)
        let first = try #require(baseline.snapshot)
        let layout = StoreLayout(root: locations.storeRoot)
        let oldCopy = layout.path(of: try #require(try await journal.entry("a.txt", folder: folder.id, at: first.id)?.storedPath))
        clock.advance(by: day)
        try Data("a2".utf8).write(to: URL(fileURLWithPath: watched + "/a.txt"))
        _ = try await store.rescan(folder: folder.id, eventID: nil, deviceUUID: nil)
        try await journal.close()

        clock.advance(by: 40 * day)
        try await runAndKill([locations.root.path, watched, "cleanup:\(clock.now().timeIntervalSince1970)"])

        journal = try await HistoryStartup.open(locations: locations, clock: clock).journal
        store = try await SnapshotStore.open(journal: journal, locations: locations)
        #expect(try await journal.pendingDeletions().isEmpty)
        var info = stat()
        #expect(lstat(oldCopy, &info) != 0)
        let check = try await journal.checkCopies(layout)
        #expect(check.missing.isEmpty && check.damaged.isEmpty, "\(check)")
        #expect(check.checked >= 2)
        try await journal.close()
    }
}

@Suite("Cleanup timing", .temporaryAPFSVolume(sizeMegabytes: 600), .timeLimit(.minutes(5)))
struct CleanupTimingTests {
    @Test("checking 20,000 copies (existence, kind and size) takes well under a second")
    func copyCheckTiming() async throws {
        try await TimingBudget.check(["copy check, 20,000 copies": .init(cpu: .seconds(1) * timingSlack)]) { meter in
            try await StoreFixture.with { fixture in
                try await offPool {
                    for index in 0..<20_000 { try fixture.write("d\(index % 200)/f\(index).txt", "file \(index)") }
                }
                _ = try await fixture.store.watch(fixture.watched)
                let check = try await meter.measure("copy check, 20,000 copies") {
                    try await fixture.journal.checkCopies(fixture.layout)
                }
                #expect(check.checked >= 20_000)
                #expect(check.missing.isEmpty && check.damaged.isEmpty)
            }
        }
    }
}
