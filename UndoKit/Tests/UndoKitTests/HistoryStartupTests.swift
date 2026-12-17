import CryptoKit
import Darwin
import Foundation
import GRDB
import Testing
@testable import UndoKit
import UndoTestSupport

/// Engine locations in a temporary directory (these tests need no clones), removed afterwards.
private final class TemporaryLocations: Sendable {
    let root: URL
    let locations: EngineLocations

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentundo-startup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        locations = EngineLocations(root: root)
    }

    var database: URL { locations.databaseURL }
    var layout: StoreLayout { StoreLayout(root: locations.storeRoot) }

    deinit {
        chmod(locations.databaseURL.path, 0o600)
        try? FileManager.default.removeItem(at: root)
    }
}

private func sha256(_ url: URL) throws -> String {
    SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
}

/// Every table's rows, in a stable order, read through a read-only connection.
private func dump(_ url: URL) throws -> String {
    var configuration = Configuration()
    configuration.readonly = true
    let queue = try DatabaseQueue(path: url.path, configuration: configuration)
    defer { try? queue.close() }
    return try queue.read { db in
        var lines: [String] = []
        for table in try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name") {
            for row in try Row.fetchAll(db, sql: "SELECT * FROM \"\(table)\" ORDER BY 1") {
                lines.append("\(table): \(row)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// The production migrations plus one from a "future" build.
private var futureMigrator: DatabaseMigrator {
    var migrator = HistorySchema.migrator
    migrator.registerMigration("v999") { db in
        try db.execute(sql: "CREATE TABLE future_feature (x INTEGER) STRICT")
    }
    return migrator
}

/// A tree of names and file contents, to show a directory was not changed.
private func listing(_ directory: URL) throws -> [String] {
    guard let enumerator = FileManager.default.enumerator(atPath: directory.path) else { return [] }
    return try enumerator.compactMap { $0 as? String }.sorted().map { name in
        let url = directory.appendingPathComponent(name)
        var isDirectory: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
        return isDirectory.boolValue ? name + "/" : name + " " + (try sha256(url))
    }
}

private func overwrite(_ url: URL, at offset: UInt64, with bytes: Data) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seek(toOffset: offset)
    try handle.write(contentsOf: bytes)
}

private func file(_ path: String) -> EntryDraft {
    EntryDraft(relativePath: path, kind: .file, storedPath: "copies/\(UUID().uuidString)")
}

@Suite("Opening the history: newer versions, other files, backups and recovery", .timeLimit(.minutes(5)))
struct HistoryStartupTests {
    @Test("a database migrated by a newer build is refused before anything is written", .safety("M77"))
    func newerVersionRefused() async throws {
        let temp = try TemporaryLocations()
        let clock = TestWallClock()
        // Written by "a newer build": the production migrations plus v999.
        let future = try await Journal.open(at: temp.database, clock: clock, migrator: futureMigrator)
        let folder = try await future.addFolder(path: "/nonexistent/project", caseSensitive: false)
        try await future.record(SnapshotDraft(folderID: folder.id, trigger: .baseline, entries: [file("a.txt")]))
        // An interrupted snapshot: the startup check would remove its directory if it ran.
        let pending = try await future.beginSnapshot(folder: folder.id)
        _ = try await StoreFiles.makePartialDirectory(pending, in: temp.layout)
        try await future.withWriter { try $0.execute(sql: "UPDATE meta SET value = '9.9' WHERE key = 'last_opened_by_version'") }
        try await future.close()

        let fileBefore = try sha256(temp.database)
        let dumpBefore = try dump(temp.database)
        let storeBefore = try listing(temp.locations.storeRoot)
        #expect(!storeBefore.isEmpty)

        await #expect(throws: Journal.OpenProblem.newerVersion("9.9")) {
            _ = try await Journal.open(at: temp.database, clock: clock)
        }
        await #expect(throws: Journal.OpenProblem.newerVersion("9.9")) {
            _ = try await HistoryStartup.open(locations: temp.locations, clock: clock)
        }
        #expect(Journal.OpenProblem.newerVersion("9.9").description
                == "History was written by a newer AgentUndo (9.9). Update AgentUndo; nothing was changed.")

        #expect(try sha256(temp.database) == fileBefore)
        #expect(try dump(temp.database) == dumpBefore)
        #expect(try listing(temp.locations.storeRoot) == storeBefore)
        #expect(!FileManager.default.fileExists(atPath: temp.root.appendingPathComponent("history.pre-v999.sqlite").path))
        // Still intact and still the newer build's: reopening with its migrator works.
        let again = try await Journal.open(at: temp.database, clock: clock, migrator: futureMigrator)
        #expect(try await again.integrityCheck() == ["ok"])
        let applied = try await again.withReader { try futureMigrator.appliedIdentifiers($0) }
        #expect(applied == ["v1", "v2", "v3", "v4", "v5", "v999"])
        try await again.close()
    }

    @Test("another application's SQLite file at our path is refused and left unchanged")
    func foreignDatabaseRefused() async throws {
        let temp = try TemporaryLocations()
        let other = try DatabaseQueue(path: temp.database.path)
        try await other.write { db in
            try db.execute(sql: "PRAGMA application_id = 1234; CREATE TABLE notes (text TEXT); INSERT INTO notes VALUES ('x')")
        }
        try other.close()
        let before = try sha256(temp.database)
        await #expect(throws: Journal.OpenProblem.notOurDatabase(applicationID: 1234)) {
            _ = try await HistoryStartup.open(locations: temp.locations, clock: TestWallClock())
        }
        #expect(try sha256(temp.database) == before)
    }

    @Test("a new history is built under a temporary name and put in place whole: interrupted, nothing is left at its place, and the next start creates it", .safety("M84"))
    func interruptedCreation() async throws {
        let temp = try TemporaryLocations()
        // Stopped in the first migration (GRDB has committed its own table, ours rolled back).
        struct Interrupted: Error {}
        var failing = DatabaseMigrator()
        failing.registerMigration("v1") { _ in throw Interrupted() }
        await #expect(throws: Interrupted.self) {
            _ = try await Journal.open(at: temp.database, clock: TestWallClock(), migrator: failing)
        }
        let directory = temp.database.deletingLastPathComponent().path
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory).filter { $0.hasPrefix("history") } == [])

        let startup = try await HistoryStartup.open(locations: temp.locations, clock: TestWallClock())
        #expect(try await startup.journal.folders().isEmpty)
        try await startup.journal.close()
        let check = try DatabaseQueue(path: temp.database.path, configuration: { var c = Configuration(); c.readonly = true; return c }())
        let id = try await check.read { try Int32.fetchOne($0, sql: "PRAGMA application_id") }
        try check.close()
        #expect(id == HistorySchema.applicationID)
    }

    @Test("leftovers of an unfinished creation are removed at start; only exact matches of their name, nothing else", .safety("M84"))
    func leftoversRemoved() async throws {
        let temp = try TemporaryLocations()
        let directory = temp.database.deletingLastPathComponent()
        let uuid = UUID().uuidString
        let leftovers = ["", "-wal", "-shm", "-journal"].map { "history.creating-\(uuid).sqlite\($0)" }
        let kept = ["history.creating-\(uuid.replacingOccurrences(of: "-", with: "")).sqlite", "history.creating-notauuid.sqlite",
                    "history.creating-\(uuid).sqlite.bak", "history.creating-\(uuid).txt", "xhistory.creating-\(uuid).sqlite",
                    "history.damaged-20261214.sqlite"]
        for name in leftovers + kept { try Data("x".utf8).write(to: directory.appendingPathComponent(name)) }
        let startup = try await HistoryStartup.open(locations: temp.locations, clock: TestWallClock())
        try await startup.journal.close()
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        #expect(names.isDisjoint(with: leftovers))
        #expect(Set(kept).isSubset(of: names))
        #expect(names.contains("history.sqlite"))
        #expect(NewHistory.isLeftover("history.creating-\(uuid).sqlite-wal"))
        #expect(!NewHistory.isLeftover("history.creating-\(uuid).sqlite-walx"))
    }

    @Test("an empty file, or a WAL or journal file without its database, at the history's place is refused and left unchanged", .safety("M84"),
          arguments: ["", "-wal", "-journal"])
    func strayFilesRefused(_ suffix: String) async throws {
        let temp = try TemporaryLocations()
        let path = temp.database.path + suffix
        try Data(suffix.isEmpty ? [] : Array("not ours".utf8)).write(to: URL(fileURLWithPath: path))
        let before = try Data(contentsOf: URL(fileURLWithPath: path))
        await #expect(throws: Journal.OpenProblem.unrecognisedFiles(["history.sqlite\(suffix)"])) {
            _ = try await HistoryStartup.open(locations: temp.locations, clock: TestWallClock())
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == before)
        let names = try FileManager.default.contentsOfDirectory(atPath: temp.database.deletingLastPathComponent().path)
        #expect(names.filter { $0.hasPrefix("history") } == ["history.sqlite\(suffix)"])
    }

    @Test("a file with tables but no application id is still refused: only a new, empty file is taken as ours", .safety("M84"))
    func unmarkedTablesRefused() async throws {
        let temp = try TemporaryLocations()
        let other = try DatabaseQueue(path: temp.database.path)
        try await other.write { try $0.execute(sql: "CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)") }
        try other.close()
        let before = try sha256(temp.database)
        await #expect(throws: Journal.OpenProblem.notOurDatabase(applicationID: 0)) {
            _ = try await HistoryStartup.open(locations: temp.locations, clock: TestWallClock())
        }
        #expect(try sha256(temp.database) == before)
    }

    @Test("v2: snapshots recorded under v1 read as exact after the migration; approximate ones are kept")
    func approximateMigration() async throws {
        let temp = try TemporaryLocations()
        let clock = TestWallClock()
        var v1Only = DatabaseMigrator()
        v1Only.registerMigration("v1", migrate: HistorySchema.v1)
        let old = try await Journal.open(at: temp.database, clock: clock, migrator: v1Only)
        let folder = try await old.addFolder(path: "/nonexistent/project", caseSensitive: false)
        let beforeID = try await old.withWriter { db in
            try db.execute(sql: """
                INSERT INTO snapshots (uuid, folder_id, created_at, trigger) VALUES ('S1', ?, 1, 'checkpoint')
                """, arguments: [folder.id])
            return db.lastInsertedRowID
        }
        try await old.close()

        let journal = try await Journal.open(at: temp.database, clock: clock)
        #expect(try await journal.snapshot(beforeID)?.approximate == false)
        let marked = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .checkpoint, entries: [],
                                                            approximate: true))
        #expect(marked.approximate)
        #expect(try await journal.snapshot(marked.id)?.approximate == true)
        try await journal.close()
    }

    @Test("v3: snapshots recorded under v2 have no approximate paths; a checkpoint's paths are kept byte for byte, newlines included",
          .safety("M80"))
    func approximatePathsMigration() async throws {
        let temp = try TemporaryLocations()
        let clock = TestWallClock()
        var v2Only = DatabaseMigrator()
        v2Only.registerMigration("v1", migrate: HistorySchema.v1)
        v2Only.registerMigration("v2", migrate: HistorySchema.v2)
        let old = try await Journal.open(at: temp.database, clock: clock, migrator: v2Only)
        let folder = try await old.addFolder(path: "/nonexistent/project", caseSensitive: false)
        let beforeID = try await old.withWriter { db in
            try db.execute(sql: """
                INSERT INTO snapshots (uuid, folder_id, created_at, trigger, approximate) VALUES ('S1', ?, 1, 'checkpoint', 1)
                """, arguments: [folder.id])
            return db.lastInsertedRowID
        }
        try await old.close()

        let journal = try await Journal.open(at: temp.database, clock: clock)
        let reread = try #require(try await journal.snapshot(beforeID))
        #expect(reread.approximate && reread.approximatePaths.isEmpty)
        let paths = ["dist", "caf\u{0065}\u{0301}/line\nbreak.txt"]
        let marked = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .checkpoint, entries: [],
                                                            approximate: true, approximatePaths: paths))
        #expect(try await journal.snapshot(marked.id)?.approximatePaths.map { Array($0.utf8) } == paths.map { Array($0.utf8) })
        await #expect(throws: Journal.Problem.self) {
            _ = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .checkpoint, entries: [],
                                                       approximate: false, approximatePaths: ["dist"]))
        }
        try await journal.close()
    }

    @Test("a database with data is backed up before a new migration runs")
    func backupBeforeMigration() async throws {
        let temp = try TemporaryLocations()
        let clock = TestWallClock()
        let v1 = try await Journal.open(at: temp.database, clock: clock)
        _ = try await v1.addFolder(path: "/nonexistent/project", caseSensitive: false)
        try await v1.close()

        var next = HistorySchema.migrator
        next.registerMigration("test-next") { db in try db.execute(sql: "CREATE TABLE added_next (x INTEGER) STRICT") }
        let migrated = try await Journal.open(at: temp.database, clock: clock, migrator: next)
        try await migrated.close()

        let backup = temp.root.appendingPathComponent("history.pre-test-next.sqlite")
        let queue = try DatabaseQueue(path: backup.path, configuration: { var c = Configuration(); c.readonly = true; return c }())
        let (applied, folders) = try await queue.read { db in
            (try HistorySchema.migrator.appliedIdentifiers(db), try Int.fetchOne(db, sql: "SELECT count(*) FROM folders"))
        }
        try queue.close()
        #expect(applied == ["v1", "v2", "v3", "v4", "v5"])
        #expect(folders == 1)
        // A new database has nothing to lose: no backup.
        let fresh = try TemporaryLocations()
        try await Journal.open(at: fresh.database, clock: clock, migrator: next).close()
        #expect(try FileManager.default.contentsOfDirectory(atPath: fresh.root.path).filter { $0.contains("pre-") }.isEmpty)
    }

    @Test("daily backups are single checked files, and only the newest three are kept")
    func dailyBackups() async throws {
        let temp = try TemporaryLocations()
        let clock = TestWallClock()
        let journal = try await Journal.open(at: temp.database, clock: clock)
        _ = try await journal.addFolder(path: "/nonexistent/project", caseSensitive: false)
        var made: [URL] = []
        for _ in 0..<5 {
            made.append(try await journal.makeBackup(in: temp.locations.backupsDirectory))
            clock.advance(by: 86_400)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: temp.locations.backupsDirectory.path).sorted()
        #expect(names == made.suffix(3).map(\.lastPathComponent).sorted())
        for url in made.suffix(3) {
            try Journal.preflightBlocking(at: url, migrator: HistorySchema.migrator, check: "integrity_check")
        }
        #expect(!names.contains { $0.hasSuffix("-wal") || $0.hasSuffix("-shm") || $0.hasSuffix(".partial") })
        try await journal.close()
    }

    @Test("a database that is not a database is replaced by the newest good backup and kept aside", .safety("M78"))
    func headerDamageRecoversFromBackup() async throws {
        let temp = try TemporaryLocations()
        let clock = TestWallClock()
        let olderTakenAt = clock.now()
        let journal = try await Journal.open(at: temp.database, clock: clock, foldersList: temp.locations.foldersListURL)
        let folder = try await journal.addFolder(path: "/nonexistent/project", caseSensitive: false)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline, entries: [file("a.txt")]))
        let older = try await journal.makeBackup(in: temp.locations.backupsDirectory)
        clock.advance(by: 86_400)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change, entries: [file("a.txt")]))
        let newest = try await journal.makeBackup(in: temp.locations.backupsDirectory)
        clock.advance(by: 3_600)
        let second = try await journal.addFolder(path: "/nonexistent/later", caseSensitive: false)
        try await journal.close()

        // The newest backup is damaged too: recovery must skip it.
        try overwrite(newest, at: 0, with: Data(repeating: 0x41, count: 100))
        try overwrite(temp.database, at: 0, with: Data(repeating: 0x5A, count: 100))
        let damagedBytes = try Data(contentsOf: temp.database)

        let outcome = try await HistoryStartup.open(locations: temp.locations, clock: clock)
        let recovery = try #require(outcome.recovery)
        #expect(recovery.source == .backup(older, takenAt: olderTakenAt))
        #expect(recovery.foldersFromList == 1)
        let kept = try #require(recovery.keptDamagedFiles.first { $0.pathExtension == "sqlite" })
        #expect(try Data(contentsOf: kept) == damagedBytes)
        #expect(FileManager.default.fileExists(atPath: older.path))

        let journalAfter = outcome.journal
        #expect(try await journalAfter.integrityCheck() == ["ok"])
        #expect(try await journalAfter.folder(folder.id) != nil)
        #expect(try await journalAfter.folder(second.id)?.path == "/nonexistent/later")
        let snapshots = try await journalAfter.withReader { try Int.fetchOne($0, sql: "SELECT count(*) FROM snapshots") }
        #expect(snapshots == 1)
        let alert = try #require(try await journalAfter.activeAlerts().first { $0.kind == AlertKind.databaseRecovered.rawValue })
        #expect(alert.details["source"] as? String == "backup")
        #expect(alert.details["backup"] as? String == older.lastPathComponent)
        #expect(alert.details["unrecognised_bytes"] as? Int == 0)
        try await journalAfter.close()
    }

    @Test("without a usable backup, a new database starts with the watched folders from the folder list")
    func recoveryWithoutBackup() async throws {
        let temp = try TemporaryLocations()
        let clock = TestWallClock()
        let journal = try await Journal.open(at: temp.database, clock: clock, foldersList: temp.locations.foldersListURL)
        let a = try await journal.addFolder(path: "/nonexistent/a", caseSensitive: false)
        let b = try await journal.addFolder(path: "/nonexistent/b", caseSensitive: true)
        try await journal.close()
        try overwrite(temp.database, at: 0, with: Data(repeating: 0, count: 64))

        let outcome = try await HistoryStartup.open(locations: temp.locations, clock: clock)
        #expect(outcome.recovery?.source == .empty)
        #expect(outcome.recovery?.foldersFromList == 2)
        let folders = try await outcome.journal.withReader {
            try Row.fetchAll($0, sql: "SELECT uuid, path, case_sensitive FROM folders ORDER BY path")
                .map { [$0["uuid"] as String, $0["path"] as String, String($0["case_sensitive"] as Bool)] }
        }
        #expect(folders == [[a.uuid, a.path, "false"], [b.uuid, b.path, "true"]])
        let alert = try #require(try await outcome.journal.activeAlerts().first)
        #expect(alert.kind == AlertKind.databaseRecovered.rawValue)
        #expect(alert.details["source"] as? String == "empty")
        try await outcome.journal.close()
    }

    @Test("an error that is not damage (no permission) is thrown, and the database is not replaced")
    func permissionErrorIsNotDamage() async throws {
        let temp = try TemporaryLocations()
        let clock = TestWallClock()
        let journal = try await Journal.open(at: temp.database, clock: clock)
        _ = try await journal.addFolder(path: "/nonexistent/a", caseSensitive: false)
        _ = try await journal.makeBackup(in: temp.locations.backupsDirectory)
        try await journal.close()
        let before = try sha256(temp.database)
        chmod(temp.database.path, 0)

        await #expect(throws: (any Error).self) {
            _ = try await HistoryStartup.open(locations: temp.locations, clock: clock)
        }
        chmod(temp.database.path, 0o600)
        #expect(try sha256(temp.database) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: temp.root.path).filter { $0.contains("damaged") }.isEmpty)
    }

    @Test("SQLITE_CORRUPT and SQLITE_NOTADB count as damage; other errors do not")
    func corruptionClassification() {
        #expect(Journal.isCorruption(DatabaseError(resultCode: .SQLITE_CORRUPT)))
        #expect(Journal.isCorruption(DatabaseError(resultCode: .SQLITE_NOTADB)))
        #expect(!Journal.isCorruption(DatabaseError(resultCode: .SQLITE_IOERR)))
        #expect(!Journal.isCorruption(DatabaseError(resultCode: .SQLITE_CANTOPEN)))
        #expect(!Journal.isCorruption(CocoaError(.fileReadNoPermission)))
    }

    @Test("a problem found at every start is one alert, updated, not one per start")
    func alertsAreNotDuplicated() async throws {
        let temp = try TemporaryLocations()
        let clock = TestWallClock()
        let journal = try await Journal.open(at: temp.database, clock: clock)
        try await journal.raiseAlert(.unrecognisedStoreData, details: ["items": 1])
        try await journal.raiseAlert(.unrecognisedStoreData, details: ["items": 2])
        var alerts = try await journal.activeAlerts()
        #expect(alerts.count == 1)
        #expect(alerts[0].details["items"] as? Int == 2)
        try await journal.dismissAlert(alerts[0].id)
        try await journal.raiseAlert(.unrecognisedStoreData, details: ["items": 3])
        alerts = try await journal.activeAlerts()
        #expect(alerts.map { $0.details["items"] as? Int } == [3])
        try await journal.close()
    }
}

@Suite("Store file removal", .timeLimit(.minutes(5)))
struct StoreFileRemovalTests {
    @Test("removing an interrupted snapshot's tree deletes symlinks as links and never follows them")
    func removeTreeDoesNotFollowSymlinks() throws {
        let temp = try TemporaryLocations()
        let manager = FileManager.default
        let outside = temp.root.appendingPathComponent("outside", isDirectory: true)
        try manager.createDirectory(at: outside, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: outside.appendingPathComponent("precious.txt"))

        // An interrupted snapshot's directory in the store, holding links to the outside.
        let layout = temp.layout
        let tree = temp.locations.storeRoot.appendingPathComponent("F/S.partial", isDirectory: true)
        try manager.createDirectory(at: tree.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: tree.appendingPathComponent("a/b/file.txt"))
        try Data("y".utf8).write(to: tree.appendingPathComponent("top.txt"))
        #expect(symlink(outside.path, tree.appendingPathComponent("a/link-to-dir").path) == 0)
        #expect(symlink(outside.path + "/precious.txt", tree.appendingPathComponent("link-to-file").path) == 0)

        try StoreFiles.removeTreeBlocking("F/S.partial", in: layout)
        #expect(!manager.fileExists(atPath: tree.path))
        #expect(try Data(contentsOf: outside.appendingPathComponent("precious.txt")) == Data("keep".utf8))
        // Gone already: fine. A file where a directory is expected: refused.
        try StoreFiles.removeTreeBlocking("F/S.partial", in: layout)
        try Data("z".utf8).write(to: temp.locations.storeRoot.appendingPathComponent("F/file"))
        #expect(throws: StoreFiles.Problem.notADirectory(layout.path(of: "F/file"))) {
            try StoreFiles.removeTreeBlocking("F/file", in: layout)
        }
        // A symlink in place of a directory above the tree is never followed.
        #expect(symlink(outside.path, temp.locations.storeRoot.appendingPathComponent("G").path) == 0)
        #expect(throws: StoreFiles.Problem.notADirectory(layout.path(of: "G"))) {
            try StoreFiles.removeTreeBlocking("G/precious.txt", in: layout)
        }
        #expect(try Data(contentsOf: outside.appendingPathComponent("precious.txt")) == Data("keep".utf8))
    }
}
