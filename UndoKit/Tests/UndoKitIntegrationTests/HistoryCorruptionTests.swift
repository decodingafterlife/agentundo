import Darwin
import Foundation
import Testing
@testable import UndoKit
import UndoTestSupport

@Suite("History database corruption", .temporaryAPFSVolume, .timeLimit(.minutes(5)))
struct HistoryCorruptionTests {
    @Test("garbage in the middle of the database: damage reported, backup restored, store untouched, damaged file kept", .safety("M78"))
    func garbageInTheMiddle() async throws {
        let files = Dictionary(uniqueKeysWithValues: (0..<60).map { ("src/file\($0).txt", "contents \($0)") })
        let fixture = try CrashFixture(files: files)
        var journal = try await fixture.start().journal
        let folder = try await journal.addFolder(path: fixture.watched.path, caseSensitive: false)
        let paths = files.keys.sorted()
        let before = try await fixture.writeSnapshot(journal, folder: folder.id, paths: paths, trigger: .baseline)
        // Begun before the backup and finished after it: in the backup it is still pending, but its
        // directory now holds a recorded snapshot the recovered history must not delete.
        try fixture.write("src/file0.txt", "edited after the backup")
        let after = try await journal.beginSnapshot(folder: folder.id)
        let backup = try await journal.makeBackup(in: fixture.locations.backupsDirectory)
        fixture.clock.advance(by: 3_600)
        try await fixture.finishSnapshot(journal, after, paths: ["src/file0.txt"])
        // Cleanup after the backup deletes the baseline's copy of src/file0.txt, which the backup's
        // entries still refer to.
        fixture.clock.advance(by: 31 * 86_400)
        let prunedCopy = StoreLayout.storedPath(before, relativePath: "src/file0.txt")
        #expect(try await journal.prune(tier: .pro).deletableStoredPaths == [prunedCopy])
        #expect(try await journal.completePendingDeletions(fixture.layout).deleted == 1)
        // Left half done when the damage happens: must not be removed by the recovered history.
        let interrupted = try await fixture.writeSnapshot(journal, folder: folder.id, paths: ["src/file1.txt"], upTo: .published)
        try await journal.close()

        let database = fixture.locations.databaseURL
        let size = try #require(try FileManager.default.attributesOfItem(atPath: database.path)[.size] as? Int)
        let pageSize = 4096
        let pages = size / pageSize
        #expect(pages >= 8)
        var generator = SystemRandomNumberGenerator()
        let garbage = Data((0..<(4 * pageSize)).map { _ in UInt8.random(in: 0...255, using: &generator) })
        let handle = try FileHandle(forWritingTo: database)
        try handle.seek(toOffset: UInt64(pages / 2 * pageSize))
        try handle.write(contentsOf: garbage)
        try handle.close()
        let damagedBytes = try Data(contentsOf: database)
        let storeBefore = try storeListing(fixture.locations.storeRoot.path)

        let outcome = try await fixture.start()
        journal = outcome.journal

        // Damage reported, and the newest good backup restored.
        let recovery = try #require(outcome.recovery)
        guard case .backup(let restored, _) = recovery.source else {
            Issue.record("expected recovery from a backup, got \(recovery.source)")
            return
        }
        #expect(restored == backup)
        #expect(try await journal.integrityCheck() == ["ok"])
        #expect(try await journal.snapshot(at: fixture.clock.now(), folder: folder.id)?.uuid == before.uuid)
        let alert = try #require(try await journal.activeAlerts().first { $0.kind == AlertKind.databaseRecovered.rawValue })
        #expect(alert.details["source"] as? String == "backup")
        #expect(alert.details["unrecognised_bytes"] as? Int64 == outcome.store.unrecognisedBytes)
        #expect(outcome.store.unrecognisedBytes > 0)

        // The damaged file is kept byte for byte, and the store is exactly as it was: nothing deleted.
        let kept = try #require(recovery.keptDamagedFiles.first { $0.pathExtension == "sqlite" })
        #expect(try Data(contentsOf: kept) == damagedBytes)
        #expect(try storeListing(fixture.locations.storeRoot.path) == storeBefore)
        // Snapshots the backup does not know are reported, not removed.
        #expect(outcome.store.unrecognised.map(\.path).sorted()
                == [after, interrupted].map { $0.folderUUID + "/" + $0.uuid }.sorted())
        #expect(outcome.store.removedIncompleteSnapshots.isEmpty)
        #expect(outcome.store.missingDirectories.isEmpty)
        // The copy deleted after the backup is flagged right away, before any restore relies on it.
        #expect(outcome.store.missingCopies == [prunedCopy])
        #expect(outcome.store.entriesMarkedMissing == 1)
        let missingAlert = try #require(try await journal.activeAlerts().first { $0.kind == AlertKind.missingCopies.rawValue })
        #expect(missingAlert.details["copies"] as? Int == 1)
        // Every other copy of the backup is there and restorable.
        let tree = try await journal.tree(folder: folder.id, at: SnapshotID.max)
        #expect(tree.count == paths.count)
        for entry in tree {
            let stored = try #require(entry.storedPath)
            if stored == prunedCopy {
                #expect(entry.issue == .missingCopy)
                continue
            }
            #expect(entry.issue == nil)
            #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.layout.path(of: stored)))
                    == Data(files[entry.relativePath]!.utf8))
        }
        try await journal.close()
    }
}
