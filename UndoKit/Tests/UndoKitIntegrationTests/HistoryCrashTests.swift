import CryptoKit
import Darwin
import Foundation
import Testing
@testable import UndoKit
import UndoTestSupport

private func sha256(_ path: String) throws -> String {
    SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: path))).map { String(format: "%02x", $0) }.joined()
}

/// Every file and directory under `root` with each file's hash, to show nothing in the store changed.
func storeListing(_ root: String) throws -> [String] {
    guard let enumerator = FileManager.default.enumerator(atPath: root) else { return [] }
    return try enumerator.compactMap { $0 as? String }.sorted().map { name in
        let path = root + "/" + name
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        return isDirectory.boolValue ? name + "/" : name + " " + (try sha256(path))
    }
}

/// A watched folder and engine locations on the test volume, with the history opened as the agent
/// opens it at startup.
struct CrashFixture {
    let volume: TemporaryAPFSVolume
    let locations: EngineLocations
    let watched: URL
    let clock: TestWallClock
    var layout: StoreLayout { StoreLayout(root: locations.storeRoot) }

    init(files: [String: String] = ["a.txt": "alpha", "sub/b.txt": "bravo"]) throws {
        volume = try TemporaryAPFSVolume.requireCurrent()
        locations = try volume.makeEngineLocations()
        watched = try volume.makeScratchDirectory(named: "watched")
        clock = TestWallClock()
        for (path, contents) in files { try write(path, contents) }
    }

    func write(_ path: String, _ contents: String) throws {
        let url = watched.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
    }

    func start() async throws -> HistoryStartup.Outcome {
        try await HistoryStartup.open(locations: locations, clock: clock)
    }

    /// The steps of writing a snapshot, in order.
    enum Step: Int, CaseIterable, Comparable, CustomTestStringConvertible {
        case begun, copied, published, recorded
        static func < (a: Step, b: Step) -> Bool { a.rawValue < b.rawValue }
        var testDescription: String { "crash after \(self)" }
    }

    /// Writes a snapshot of `paths` (cloned from the watched folder) up to and including `step`.
    @discardableResult
    func writeSnapshot(_ journal: Journal, folder: FolderID, paths: [String], upTo step: Step = .recorded,
                       trigger: SnapshotTrigger = .change) async throws -> PendingSnapshot {
        let pending = try await journal.beginSnapshot(folder: folder)
        if step == .begun { return pending }
        try await finishSnapshot(journal, pending, paths: paths, upTo: step, trigger: trigger)
        return pending
    }

    /// Continues a snapshot begun with `beginSnapshot`: copies, publish, record, up to `step`.
    func finishSnapshot(_ journal: Journal, _ pending: PendingSnapshot, paths: [String], upTo step: Step = .recorded,
                        trigger: SnapshotTrigger = .change) async throws {
        let partial = try await StoreFiles.makePartialDirectory(pending, in: layout)
        for path in paths {
            let destination = partial + "/" + path
            try FileManager.default.createDirectory(atPath: (destination as NSString).deletingLastPathComponent,
                                                    withIntermediateDirectories: true)
            guard clonefile(watched.path + "/" + path, destination, UInt32(CLONE_NOFOLLOW)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        if step == .copied { return }
        try await StoreFiles.publish(pending, in: layout)
        if step == .published { return }
        try await journal.record(SnapshotDraft(
            uuid: pending.uuid, folderID: pending.folderID, trigger: trigger,
            entries: paths.map { EntryDraft(relativePath: $0, kind: .file,
                                            storedPath: StoreLayout.storedPath(pending, relativePath: $0)) }))
    }

    /// Something the history does not know, planted in the folder's store directory.
    func plantUnrecognised(folderUUID: String) throws -> String {
        let relative = folderUUID + "/planted-by-test"
        let directory = locations.storeRoot.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 100_000).write(to: directory.appendingPathComponent("data.bin"))
        return relative
    }
}

/// Checks that hold after every startup check: no row points at a missing or `.partial` copy, and
/// nothing is left pending.
private func expectConsistent(_ journal: Journal, _ fixture: CrashFixture,
                              sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let storedPaths = try await journal.withReader {
        try String.fetchAll($0, sql: "SELECT stored_path FROM entries WHERE stored_path IS NOT NULL")
    }
    for path in storedPaths {
        #expect(!path.contains(".partial"), sourceLocation: sourceLocation)
        #expect(FileManager.default.fileExists(atPath: fixture.layout.path(of: path)), "\(path)", sourceLocation: sourceLocation)
    }
    #expect(try await journal.pendingSnapshots().isEmpty, sourceLocation: sourceLocation)
    #expect(try await journal.pendingDeletions().isEmpty, sourceLocation: sourceLocation)
}

@Suite("History and store after a crash", .temporaryAPFSVolume, .timeLimit(.minutes(5)))
struct HistoryCrashTests {
    @Test("a snapshot interrupted at any step leaves no trace; a recorded one is complete", .safety("M73", "M75"), arguments: CrashFixture.Step.allCases)
    func crashWhileWritingSnapshot(step: CrashFixture.Step) async throws {
        let fixture = try CrashFixture()
        var journal = try await fixture.start().journal
        let folder = try await journal.addFolder(path: fixture.watched.path, caseSensitive: false)
        let baseline = try await fixture.writeSnapshot(journal, folder: folder.id, paths: ["a.txt", "sub/b.txt"],
                                                       trigger: .baseline)
        let planted = try fixture.plantUnrecognised(folderUUID: folder.uuid)
        try fixture.write("a.txt", "alpha, edited")
        let interrupted = try await fixture.writeSnapshot(journal, folder: folder.id, paths: ["a.txt"], upTo: step)
        let baselineFiles = try storeListing(fixture.layout.snapshotDirectory(baseline))
        let plantedFiles = try storeListing(fixture.layout.path(of: planted))
        try await journal.close()  // the agent dies here

        let outcome = try await fixture.start()
        journal = outcome.journal
        try await expectConsistent(journal, fixture)
        let manager = FileManager.default
        #expect(!manager.fileExists(atPath: fixture.layout.partialDirectory(interrupted)))
        let recorded = try await journal.withReader {
            try Bool.fetchOne($0, sql: "SELECT EXISTS (SELECT 1 FROM snapshots WHERE uuid = ?)", arguments: [interrupted.uuid])
        }
        if step == .recorded {
            #expect(recorded == true)
            #expect(outcome.store.removedIncompleteSnapshots.isEmpty)
            #expect(try sha256(fixture.layout.snapshotDirectory(interrupted) + "/a.txt") == sha256(fixture.watched.path + "/a.txt"))
        } else {
            #expect(recorded == false)
            #expect(outcome.store.removedIncompleteSnapshots == [interrupted.uuid])
            #expect(!manager.fileExists(atPath: fixture.layout.snapshotDirectory(interrupted)))
        }
        // The completed baseline and the unrecognised folder are untouched; the latter is reported.
        #expect(try storeListing(fixture.layout.snapshotDirectory(baseline)) == baselineFiles)
        #expect(try storeListing(fixture.layout.path(of: planted)) == plantedFiles)
        #expect(outcome.store.unrecognised.map(\.path) == [planted])
        #expect(outcome.store.unrecognisedBytes >= 100_000)
        let alert = try #require(try await journal.activeAlerts().first { $0.kind == AlertKind.unrecognisedStoreData.rawValue })
        #expect(alert.details["bytes"] as? Int64 == outcome.store.unrecognisedBytes)
        #expect(alert.details["paths"] as? [String] == [planted])

        // A second start finds nothing more to do and still keeps the unrecognised folder.
        try await journal.close()
        let again = try await fixture.start()
        #expect(again.store.removedIncompleteSnapshots.isEmpty)
        #expect(again.store.unrecognised.map(\.path) == [planted])
        #expect(try await again.journal.activeAlerts().filter { $0.kind == AlertKind.unrecognisedStoreData.rawValue }.count == 1)
        try await again.journal.close()
    }

    enum DeletionStep: CaseIterable, CustomTestStringConvertible {
        /// Entries removed and copies queued in one transaction; no file deleted yet.
        case queued
        /// Files deleted; their `pending_deletions` rows still there.
        case filesDeleted
        case finished
        var testDescription: String { "crash after \(self)" }
    }

    @Test("cleanup interrupted at any step finishes at startup, and keeps copies a renamed path still uses", .safety("M74", "R2"),
          arguments: DeletionStep.allCases)
    func crashWhileDeleting(step: DeletionStep) async throws {
        let fixture = try CrashFixture()
        var journal = try await fixture.start().journal
        let folder = try await journal.addFolder(path: fixture.watched.path, caseSensitive: false)
        let s1 = try await fixture.writeSnapshot(journal, folder: folder.id, paths: ["a.txt", "sub/b.txt"], trigger: .baseline)
        fixture.clock.advance(by: 3_600)
        try fixture.write("a.txt", "alpha, edited")
        try await fixture.writeSnapshot(journal, folder: folder.id, paths: ["a.txt"])
        // sub/b.txt renamed to c.txt: the new entry reuses s1's copy.
        fixture.clock.advance(by: 3_600)
        let sharedCopy = StoreLayout.storedPath(s1, relativePath: "sub/b.txt")
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change, entries: [
            EntryDraft(relativePath: "sub/b.txt", kind: .deleted, movedTo: "c.txt"),
            EntryDraft(relativePath: "c.txt", kind: .file, movedFrom: "sub/b.txt", storedPath: sharedCopy),
        ]))
        let sharedHash = try sha256(fixture.layout.path(of: sharedCopy))
        let oldCopy = StoreLayout.storedPath(s1, relativePath: "a.txt")

        fixture.clock.advance(by: 31 * 86_400)
        let pruned = try await journal.prune(tier: .pro)
        #expect(pruned.deletableStoredPaths == [oldCopy])
        // A queued copy that an entry refers to (as after a bug or a race) must be kept.
        try await journal.withWriter {
            try $0.execute(sql: "INSERT INTO pending_deletions (stored_path, queued_at) VALUES (?, 0)", arguments: [sharedCopy])
        }
        switch step {
        case .queued: break
        case .filesDeleted:
            let layout = fixture.layout
            _ = try await StoreFiles.perform { try StoreFiles.removeCopyBlocking(oldCopy, in: layout) }
        case .finished:
            try await journal.withWriter { try $0.execute(sql: "DELETE FROM pending_deletions WHERE stored_path = ?", arguments: [sharedCopy]) }
            let result = try await journal.completePendingDeletions(fixture.layout)
            #expect(result.deleted == 1)
        }
        try await journal.close()

        let outcome = try await fixture.start()
        journal = outcome.journal
        try await expectConsistent(journal, fixture)
        #expect(!FileManager.default.fileExists(atPath: fixture.layout.path(of: oldCopy)))
        #expect(try sha256(fixture.layout.path(of: sharedCopy)) == sharedHash)
        #expect(outcome.store.keptReferencedCopies == (step == .finished ? [] : [sharedCopy]))
        #expect(outcome.store.deletedCopies == (step == .queued ? 1 : 0))
        // s1's row is gone (its own entries were all superseded), but its directory still holds the
        // shared copy, so it is known, not unrecognised.
        #expect(outcome.store.unrecognised.isEmpty)
        #expect(try await journal.activeAlerts().isEmpty)
        let restored = try await journal.tree(folder: folder.id, at: SnapshotID.max)
        #expect(restored.map(\.relativePath) == ["a.txt", "c.txt"])
        try await journal.close()
    }

    @Test("a pending row naming a recorded snapshot never removes that snapshot's directory", .safety("M73"))
    func pendingRowForRecordedSnapshot() async throws {
        let fixture = try CrashFixture()
        var journal = try await fixture.start().journal
        let folder = try await journal.addFolder(path: fixture.watched.path, caseSensitive: false)
        let recorded = try await fixture.writeSnapshot(journal, folder: folder.id, paths: ["a.txt", "sub/b.txt"])
        let files = try storeListing(fixture.layout.snapshotDirectory(recorded))
        // Cannot happen through `record` (it deletes the row in the same transaction); a database
        // edited by hand or by a future bug must still not cost a recorded snapshot.
        try await journal.withWriter {
            try $0.execute(sql: "INSERT INTO pending_snapshots (uuid, folder_id, started_at) VALUES (?, ?, 0)",
                           arguments: [recorded.uuid, folder.id])
        }
        try await journal.close()

        let outcome = try await fixture.start()
        journal = outcome.journal
        #expect(try storeListing(fixture.layout.snapshotDirectory(recorded)) == files)
        try await expectConsistent(journal, fixture)
        try await journal.close()
    }

    @Test("a recorded snapshot whose directory is gone is flagged, not dropped, and raises an alert", .safety("M76"))
    func missingSnapshotDirectory() async throws {
        let fixture = try CrashFixture()
        var journal = try await fixture.start().journal
        let folder = try await journal.addFolder(path: fixture.watched.path, caseSensitive: false)
        let lost = try await fixture.writeSnapshot(journal, folder: folder.id, paths: ["a.txt", "sub/b.txt"], trigger: .baseline)
        try await journal.close()
        // Possible only if a power loss reorders writes despite the barriers.
        try FileManager.default.removeItem(atPath: fixture.layout.snapshotDirectory(lost))

        let outcome = try await fixture.start()
        journal = outcome.journal
        #expect(outcome.store.missingDirectories == [lost.folderUUID + "/" + lost.uuid])
        #expect(outcome.store.entriesMarkedMissing == 2)
        let issues = try await journal.withReader { try String.fetchAll($0, sql: "SELECT issue FROM entries ORDER BY rel_path") }
        #expect(issues == ["missing_copy", "missing_copy"])
        let alert = try #require(try await journal.activeAlerts().first)
        #expect(alert.kind == AlertKind.missingCopies.rawValue)
        #expect(alert.details["entries"] as? Int == 2)
        try await journal.close()
    }
}
