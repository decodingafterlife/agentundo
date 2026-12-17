import Foundation
import GRDB
import Testing
import UndoIPC
@testable import UndoKit
import UndoTestSupport

private let day: TimeInterval = 86_400

/// A journal on a database in its own temporary directory (no clones needed here), with a test clock.
private final class JournalFixture: Sendable {
    let directory: URL
    let clock: TestWallClock
    let journal: Journal

    private init(directory: URL, clock: TestWallClock, journal: Journal) {
        self.directory = directory
        self.clock = clock
        self.journal = journal
    }

    static func make() async throws -> JournalFixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentundo-journal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let clock = TestWallClock()
        let journal = try await Journal.open(at: directory.appendingPathComponent("history.sqlite"), clock: clock)
        return JournalFixture(directory: directory, clock: clock, journal: journal)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

private func file(_ path: String, stored: String? = nil, movedFrom: String? = nil) -> EntryDraft {
    EntryDraft(relativePath: path, kind: .file, movedFrom: movedFrom, storedPath: stored ?? "copies/\(UUID().uuidString)")
}

private func deleted(_ path: String, movedTo: String? = nil) -> EntryDraft {
    EntryDraft(relativePath: path, kind: .deleted, movedTo: movedTo)
}

private func dir(_ path: String, movedFrom: String? = nil) -> EntryDraft {
    EntryDraft(relativePath: path, kind: .dir, movedFrom: movedFrom)
}

@Suite("History database", .timeLimit(.minutes(5)))
struct JournalTests {
    @Test("a checkpoint's reasons for being approximate are kept: per path, or one for the checkpoint; a code this build does not know is left out")
    func approximateReasonsKept() async throws {
        let fixture = try await JournalFixture.make()
        let journal = fixture.journal
        let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: false)
        var draft = SnapshotDraft(folderID: folder.id, trigger: .checkpoint, label: "r7", entries: [], approximate: true,
                                  approximatePaths: ["a/d/h", "b"])
        draft.approximateReasons = ["a/d/h": [.markerTimeout], "b": [.changedAfterMarker, .laterEvent]]
        let recorded = try await journal.record(draft)
        var whole = SnapshotDraft(folderID: folder.id, trigger: .checkpoint, label: "r8", entries: [], approximate: true)
        whole.approximateReason = .markerTimeout
        let wholeRecorded = try await journal.record(whole)
        let plain = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .checkpoint, entries: []))

        let read = try #require(try await journal.snapshot(recorded.id))
        #expect(read.approximateReasons == ["a/d/h": [.markerTimeout], "b": [.changedAfterMarker, .laterEvent]])
        #expect(read.approximateReason == nil)
        #expect(try await journal.snapshot(wholeRecorded.id)?.approximateReason == .markerTimeout)
        let none = try #require(try await journal.snapshot(plain.id))
        #expect(none.approximateReasons.isEmpty && none.approximateReason == nil)

        try await journal.withWriter { db in
            try db.execute(sql: """
                UPDATE snapshots SET approximate_reasons = '{"b":["from_a_newer_build","later_event"]}',
                  approximate_reason = 'from_a_newer_build' WHERE id = ?
                """, arguments: [recorded.id])
        }
        let newer = try #require(try await journal.snapshot(recorded.id))
        #expect(newer.approximateReasons == ["b": [.laterEvent]] && newer.approximateReason == nil)
    }

    @Test("WAL, full sync with barrier flushes, foreign keys and our application id")
    func databaseSettings() async throws {
        let fixture = try await JournalFixture.make()
        let writer = try await fixture.journal.withWriter { db in
            try [
                String.fetchOne(db, sql: "PRAGMA journal_mode")!,
                String(Int.fetchOne(db, sql: "PRAGMA synchronous")!),
                String(Int.fetchOne(db, sql: "PRAGMA fullfsync")!),
                String(Int.fetchOne(db, sql: "PRAGMA checkpoint_fullfsync")!),
                String(Int.fetchOne(db, sql: "PRAGMA foreign_keys")!),
                String(Int32.fetchOne(db, sql: "PRAGMA application_id")!),
            ]
        }
        #expect(writer == ["wal", "2", "1", "1", "1", String(HistorySchema.applicationID)])
        let readerFullFsync = try await fixture.journal.withReader { try Int.fetchOne($0, sql: "PRAGMA fullfsync") }
        #expect(readerFullFsync == 1)
    }

    @Test("database work runs on GRDB's queues, never on the Swift concurrency pool")
    func databaseWorkOffThePool() async throws {
        let fixture = try await JournalFixture.make()
        let label: @Sendable (Database) -> String = { _ in String(cString: __dispatch_queue_get_label(nil)) }
        let readLabel = try await fixture.journal.withReader(label)
        let writeLabel = try await fixture.journal.withWriter(label)
        #expect(readLabel.hasPrefix("UndoKit.history"))
        #expect(writeLabel.hasPrefix("UndoKit.history"))
    }

    @Test("a path's state at a time is its newest entry at or before that time")
    func stateAtTime() async throws {
        let fixture = try await JournalFixture.make()
        let journal = fixture.journal
        let clock = fixture.clock
        let start = clock.now()
        let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: false)
        let s1 = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline,
                                                        entries: [file("a.txt", stored: "v1")]))
        clock.advance(by: 60)
        let s2 = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change,
                                                        entries: [file("a.txt", stored: "v2")]))
        clock.advance(by: 60)
        let s3 = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change,
                                                        entries: [deleted("a.txt")]))

        #expect(try await journal.snapshot(at: start.addingTimeInterval(-1), folder: folder.id) == nil)
        #expect(try await journal.snapshot(at: start.addingTimeInterval(30), folder: folder.id)?.id == s1.id)
        #expect(try await journal.snapshot(at: start.addingTimeInterval(60), folder: folder.id)?.id == s2.id)
        #expect(try await journal.snapshot(at: start.addingTimeInterval(1000), folder: folder.id)?.id == s3.id)

        let atS1 = try await journal.entry("a.txt", folder: folder.id, at: s1.id)
        let atS2 = try await journal.entry("a.txt", folder: folder.id, at: s2.id)
        let atS3 = try await journal.entry("a.txt", folder: folder.id, at: s3.id)
        #expect(atS1?.storedPath == "v1")
        #expect(atS1?.supersededAt == s2.createdAt)
        #expect(atS2?.storedPath == "v2")
        #expect(atS2?.supersededAt == s3.createdAt)
        #expect(atS3?.kind == .deleted)
        #expect(atS3?.supersededAt == nil)
    }

    @Test("all metadata round-trips exactly, including extreme file times", .safety("R5"))
    func metadataRoundTrips() async throws {
        let fixture = try await JournalFixture.make()
        let folder = try await fixture.journal.addFolder(path: "/tmp/project", caseSensitive: false)
        let draft = EntryDraft(
            relativePath: "x", kind: .symlink, inode: .max, size: 123, mode: 0o120755, bsdFlags: 0x4000_0020,
            mtime: FileTime(seconds: -62_135_596_800, nanoseconds: 999_999_999),
            btime: FileTime(seconds: 253_402_300_799, nanoseconds: 1), ctime: FileTime(seconds: 0, nanoseconds: 0),
            linkTarget: Data([0x2E, 0x2E, 0xFF, 0x00, 0x2F]), storedPath: "s/x", issue: .metadataNotPreserved)
        let snapshot = try await fixture.journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline,
                                                                      entries: [draft]))
        let entry = try #require(try await fixture.journal.entry("x", folder: folder.id, at: snapshot.id))
        #expect(entry.inode == draft.inode)
        #expect(entry.size == draft.size)
        #expect(entry.mode == draft.mode)
        #expect(entry.bsdFlags == draft.bsdFlags)
        #expect(entry.mtime == draft.mtime)
        #expect(entry.btime == draft.btime)
        #expect(entry.ctime == draft.ctime)
        #expect(entry.linkTarget == draft.linkTarget)
        #expect(entry.issue == .metadataNotPreserved)
    }

    @Test("a case-only rename is the same path on a case-insensitive volume", .safety("M33"))
    func caseOnlyRenameInsensitive() async throws {
        let fixture = try await JournalFixture.make()
        let journal = fixture.journal
        let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: false)
        let s1 = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline,
                                                        entries: [file("Foo", stored: "c1")]))
        let s2 = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change,
                                                        entries: [file("foo", stored: "c1", movedFrom: "Foo")]))
        #expect(try await journal.entry("FOO", folder: folder.id, at: s1.id)?.relativePath == "Foo")
        let now = try await journal.entry("FOO", folder: folder.id, at: s2.id)
        #expect(now?.relativePath == "foo")
        #expect(now?.movedFrom == "Foo")
        #expect(try await journal.tree(folder: folder.id, at: s2.id).map(\.relativePath) == ["foo"])
    }

    @Test("Foo and foo are different paths on a case-sensitive volume", .safety("M33"))
    func caseSensitiveVolume() async throws {
        let fixture = try await JournalFixture.make()
        let journal = fixture.journal
        let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: true)
        let snapshot = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline,
                                                              entries: [file("Foo"), file("foo")]))
        #expect(try await journal.tree(folder: folder.id, at: snapshot.id).map(\.relativePath) == ["Foo", "foo"])
        #expect(try await journal.entry("FOO", folder: folder.id, at: snapshot.id) == nil)
    }

    @Test("composed and decomposed forms are one path, and the stored name keeps its exact form", .safety("M33"),
          arguments: [false, true])
    func normalizationForms(caseSensitive: Bool) async throws {
        let fixture = try await JournalFixture.make()
        let journal = fixture.journal
        let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: caseSensitive)
        let composed = "caf\u{E9}/r\u{E9}sum\u{E9}.txt"
        let snapshot = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline,
                                                              entries: [file(composed)]))
        let found = try #require(try await journal.entry("cafe\u{301}/re\u{301}sume\u{301}.txt",
                                                         folder: folder.id, at: snapshot.id))
        #expect(Array(found.relativePath.utf8) == Array(composed.utf8))
        await #expect(throws: Journal.Problem.duplicatePath("cafe\u{301}")) {
            try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change,
                                                   entries: [file("caf\u{E9}"), file("cafe\u{301}")]))
        }
    }

    @Test("a rename is a deletion at the old path and a new entry at the new one")
    func renameModel() async throws {
        let fixture = try await JournalFixture.make()
        let journal = fixture.journal
        let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: false)
        let s1 = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline, entries: [
            dir("src"), file("src/a.swift", stored: "s1/src/a.swift"), file("src0", stored: "s1/src0"),
            file("src.txt", stored: "s1/src.txt"),
        ]))
        let s2 = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change, entries: [
            deleted("src", movedTo: "lib"), deleted("src/a.swift", movedTo: "lib/a.swift"),
            dir("lib", movedFrom: "src"), file("lib/a.swift", stored: "s1/src/a.swift", movedFrom: "src/a.swift"),
        ]))
        #expect(try await journal.tree(folder: folder.id, at: s1.id, under: "src").map(\.relativePath) == ["src/a.swift"])
        #expect(try await journal.tree(folder: folder.id, at: s2.id, under: "src").isEmpty)
        #expect(try await journal.tree(folder: folder.id, at: s2.id, under: "LIB").map(\.relativePath) == ["lib/a.swift"])
        #expect(try await journal.tree(folder: folder.id, at: s2.id).map(\.relativePath)
                == ["lib", "lib/a.swift", "src.txt", "src0"])
        let old = try await journal.entry("src/a.swift", folder: folder.id, at: s2.id)
        #expect(old?.kind == .deleted)
        #expect(old?.movedTo == "lib/a.swift")
    }

    @Test("snapshot times never go backwards when the wall clock does")
    func monotonicTimes() async throws {
        let fixture = try await JournalFixture.make()
        let journal = fixture.journal
        let clock = fixture.clock
        let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: false)
        let s1 = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline, entries: [file("a")]))
        clock.advance(by: -3600)
        let s2 = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change, entries: [file("a")]))
        #expect(s2.createdAt >= s1.createdAt)
        #expect(try await journal.snapshot(at: s1.createdAt, folder: folder.id)?.id == s2.id)
    }

    @Test("invalid snapshots are rejected and leave nothing behind")
    func invalidDraftsRejected() async throws {
        let fixture = try await JournalFixture.make()
        let journal = fixture.journal
        let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: false)
        let bad: [[EntryDraft]] = [
            [file("Foo"), file("foo")],
            [file("a/../b")],
            [file("/abs")],
            [EntryDraft(relativePath: "a", kind: .deleted, storedPath: "x")],
            [EntryDraft(relativePath: "a", kind: .deleted, movedFrom: "b")],
            [EntryDraft(relativePath: "a", kind: .file, movedTo: "b")],
            [file("a", stored: "../outside")],
            [file("a", stored: "/abs/copy")],
            [file("a", movedFrom: "../x")],
        ]
        for entries in bad {
            await #expect(throws: Journal.Problem.self) {
                try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change, entries: entries))
            }
        }
        await #expect(throws: Journal.Problem.unknownFolder(999)) {
            try await journal.record(SnapshotDraft(folderID: 999, trigger: .change, entries: [file("a")]))
        }
        await #expect(throws: Journal.Problem.self) {
            try await journal.record(SnapshotDraft(folderID: nil, trigger: .checkpoint, entries: [file("a")]))
        }
        let counts = try await journal.withReader { db in
            try [Int.fetchOne(db, sql: "SELECT count(*) FROM snapshots")!, Int.fetchOne(db, sql: "SELECT count(*) FROM entries")!]
        }
        #expect(counts == [0, 0])
    }

    @Test("an agent session's changes come back in order")
    func sessionChanges() async throws {
        let fixture = try await JournalFixture.make()
        let journal = fixture.journal
        let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: false)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline, entries: [file("a"), file("b")]))
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change, sessionID: "run-1", entries: [file("b")]))
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change, sessionID: "run-2", entries: [file("a")]))
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change, sessionID: "run-1",
                                               entries: [deleted("a"), file("c")]))
        let changes = try await journal.changes(inSession: "run-1")
        #expect(changes.map(\.relativePath) == ["b", "a", "c"])
        #expect(changes.map(\.kind) == [.file, .deleted, .file])
    }

    // MARK: Retention

    @Test("retention windows: 7 days free, 30 days Pro", .safety("M24"))
    func retentionWindows() async throws {
        #expect(RetentionPolicy.standard == RetentionPolicy(freeDays: 7, proDays: 30))
        let fixture = try await JournalFixture.make()
        let now = fixture.clock.now()
        #expect(await fixture.journal.restorableSince(tier: .free) == now.addingTimeInterval(-7 * day))
        #expect(await fixture.journal.restorableSince(tier: .pro) == now.addingTimeInterval(-30 * day))
    }

    @Test("a file unchanged for 60 days and deleted yesterday can still be restored", .safety("M31"), arguments: [LicenseTier.free, .pro])
    func unchangedThenDeletedIsRestorable(tier: LicenseTier) async throws {
        let fixture = try await JournalFixture.make()
        let journal = fixture.journal
        let clock = fixture.clock
        let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: false)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline, entries: [file("old.txt", stored: "base/old.txt")]))
        clock.advance(by: 59 * day)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change, entries: [deleted("old.txt")]))
        clock.advance(by: 1 * day)

        let result = try await journal.prune(tier: tier)
        #expect(result.deletableStoredPaths.isEmpty)
        let twoDaysAgo = try #require(try await journal.snapshot(at: clock.now().addingTimeInterval(-2 * day), folder: folder.id))
        let entry = try await journal.entry("old.txt", folder: folder.id, at: twoDaysAgo.id)
        #expect(entry?.kind == .file)
        #expect(entry?.storedPath == "base/old.txt")
    }

    @Test("Rule 2: latest copy never pruned", .safety("R2", "M23"), arguments: [LicenseTier.free, .pro])
    func rule2_latestCopyNeverPruned(tier: LicenseTier) async throws {
        let fixture = try await JournalFixture.make()
        let journal = fixture.journal
        let clock = fixture.clock
        let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: false)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline,
                                               entries: [file("a", stored: "a1"), file("b", stored: "b1")]))
        clock.advance(by: 1 * day)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change, entries: [file("a", stored: "a2")]))
        clock.advance(by: 365 * day)

        let result = try await journal.prune(tier: tier)
        #expect(result.deletableStoredPaths == ["a1"])
        let latest = try #require(try await journal.snapshot(at: clock.now(), folder: folder.id))
        #expect(try await journal.tree(folder: folder.id, at: latest.id).map(\.storedPath) == ["a2", "b1"])
        #expect(try await journal.pendingDeletions() == ["a1"])
        try await journal.finishDeletions(["a1"])
        #expect(try await journal.pendingDeletions().isEmpty)
    }

    @Test("free keeps replaced versions 7 days, Pro 30")
    func tierWindows() async throws {
        for (tier, age, kept) in [(LicenseTier.free, 6.9, true), (.free, 7.1, false), (.pro, 7.1, true),
                                  (.pro, 29.9, true), (.pro, 30.1, false)] {
            let fixture = try await JournalFixture.make()
            let journal = fixture.journal
            let clock = fixture.clock
            let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: false)
            try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline, entries: [file("a", stored: "a1")]))
            try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change, entries: [file("a", stored: "a2")]))
            clock.advance(by: age * day)
            let result = try await journal.prune(tier: tier)
            #expect(result.deletableStoredPaths == (kept ? [] : ["a1"]), "\(tier) after \(age) days")
        }
    }

    @Test("a copy shared by a renamed path is kept while any entry refers to it", .safety("R2", "M32"))
    func sharedCopiesKept() async throws {
        let fixture = try await JournalFixture.make()
        let journal = fixture.journal
        let clock = fixture.clock
        let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: false)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline, entries: [
            dir("src"), file("src/a", stored: "s1/src/a"), file("src/b", stored: "s1/src/b"),
        ]))
        clock.advance(by: 1 * day)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change, entries: [
            deleted("src", movedTo: "lib"), deleted("src/a", movedTo: "lib/a"), deleted("src/b", movedTo: "lib/b"),
            dir("lib", movedFrom: "src"), file("lib/a", stored: "s1/src/a", movedFrom: "src/a"),
            file("lib/b", stored: "s1/src/b", movedFrom: "src/b"),
        ]))
        clock.advance(by: 1 * day)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change, entries: [file("lib/b", stored: "s3/lib/b")]))
        clock.advance(by: 31 * day)

        let result = try await journal.prune(tier: .pro)
        #expect(result.deletableStoredPaths == ["s1/src/b"])   // replaced at lib/b; s1/src/a is still lib/a's copy
        let latest = try #require(try await journal.snapshot(at: clock.now(), folder: folder.id))
        #expect(try await journal.tree(folder: folder.id, at: latest.id).map(\.storedPath) == [nil, "s1/src/a", "s3/lib/b"])
    }

    @Test("old deletions and empty snapshots are removed with the history they followed")
    func tombstonesAndEmptySnapshotsRemoved() async throws {
        let fixture = try await JournalFixture.make()
        let journal = fixture.journal
        let clock = fixture.clock
        let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: false)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline, entries: [file("gone", stored: "g1"), file("kept", stored: "k1")]))
        clock.advance(by: 1 * day)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change, entries: [deleted("gone")]))
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .checkpoint, label: "before: rm", entries: []))
        clock.advance(by: 31 * day)

        let result = try await journal.prune(tier: .pro)
        #expect(result.deletableStoredPaths == ["g1"])
        #expect(result.removedEntries == 2)
        #expect(result.removedSnapshots == 2)
        let remaining = try await journal.withReader { db in
            try String.fetchAll(db, sql: "SELECT rel_path FROM entries ORDER BY rel_path")
        }
        #expect(remaining == ["kept"])
        // Nothing left to remove: a second pass changes nothing.
        let again = try await journal.prune(tier: .pro)
        #expect(again == PruneResult(cutoff: again.cutoff, removedEntries: 0, removedSnapshots: 0, deletableStoredPaths: []))
    }
}
