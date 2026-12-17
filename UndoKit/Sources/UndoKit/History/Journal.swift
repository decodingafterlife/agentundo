import Darwin
import Foundation
import GRDB

/// The history database: watched folders, snapshots and their entries. The only owner of the
/// database, running only in the agent.
///
/// Database work never blocks Swift concurrency's thread pool (one thread per core): opening and
/// migrating run on a dedicated queue, and everything after uses GRDB's async API, which runs each
/// closure on the database's own serial queues.
public actor Journal {
    public enum Problem: Error, Equatable, CustomStringConvertible {
        case unknownFolder(FolderID)
        case notAbsolute(String)
        case invalidPath(String, PathKey.Problem)
        case duplicatePath(String)
        case invalidEntry(String)
        case invalidStoredPath(String)
        case backupFailed(String)

        public var description: String {
            switch self {
            case .unknownFolder(let id): "no watched folder with id \(id)"
            case .notAbsolute(let path): "folder path is not absolute: \(path)"
            case .invalidPath(let path, let problem): "\(problem): \(path)"
            case .duplicatePath(let path): "path appears twice in one snapshot: \(path)"
            case .invalidEntry(let reason): "invalid entry: \(reason)"
            case .invalidStoredPath(let path): "stored path must be relative to the store: \(path)"
            case .backupFailed(let reason): "database backup failed: \(reason)"
            }
        }
    }

    /// Why a history database was not opened. Nothing was written in any of these cases.
    public enum OpenProblem: Error, Equatable, CustomStringConvertible {
        /// A newer AgentUndo migrated the database; `version` is the last one that opened it.
        case newerVersion(String?)
        /// The file is an SQLite database, but not one of ours.
        case notOurDatabase(applicationID: Int32)
        /// SQLite reports the file as corrupt or not a database, or `quick_check` failed.
        case damaged(String)
        /// Files at the history's place that AgentUndo did not make whole: an empty file, or a
        /// journal or WAL file without its database. Nothing is created over them.
        case unrecognisedFiles([String])

        public var description: String {
            switch self {
            case .newerVersion(let version):
                "History was written by a newer AgentUndo (\(version ?? "unknown version")). Update AgentUndo; nothing was changed."
            case .notOurDatabase(let id):
                "the history file belongs to another application (application_id \(id)); nothing was changed"
            case .damaged(let reason): "the history database is damaged: \(reason)"
            case .unrecognisedFiles(let names):
                "files AgentUndo did not make are where its history goes (\(names.joined(separator: ", "))); nothing was changed"
            }
        }
    }

    let pool: DatabasePool
    let clock: any WallClock
    let foldersList: URL?

    private static let openQueue = DispatchQueue(label: "UndoKit.Journal.open")

    private init(pool: DatabasePool, clock: any WallClock, foldersList: URL?) {
        self.pool = pool
        self.clock = clock
        self.foldersList = foldersList
    }

    /// Opens (creating if needed) and migrates the database at `url`.
    ///
    /// Before anything is written, a read-only connection checks that the file is ours
    /// (`application_id`), that no newer build migrated it, and `quick_check`. A newer or foreign
    /// database throws `OpenProblem` without a single write. Corruption, found by the check or by
    /// SQLite at any point while opening, throws `OpenProblem.damaged`; any other error (permissions,
    /// a full disk) is thrown as is and never taken for damage. Before a migration runs on a database
    /// that already has data, it is backed up as `history.pre-<migration>.sqlite` next to it.
    ///
    /// `foldersList` is rewritten whenever a folder is added: the watched folders survive a damaged
    /// database even without a backup.
    ///
    /// `fullCheck` runs `integrity_check` (every page) instead of `quick_check`: used when SQLite
    /// reported corruption while running, which `quick_check` can miss.
    public static func open(at url: URL, clock: any WallClock, foldersList: URL? = nil,
                            fullCheck: Bool = false) async throws -> Journal {
        try await open(at: url, clock: clock, foldersList: foldersList, migrator: HistorySchema.migrator,
                       fullCheck: fullCheck)
    }

    static func open(at url: URL, clock: any WallClock, foldersList: URL? = nil,
                     migrator: DatabaseMigrator, fullCheck: Bool = false) async throws -> Journal {
        let check = fullCheck ? "integrity_check" : "quick_check"
        let pool = try await onOpenQueue { try openBlocking(at: url, migrator: migrator, check: check) }
        return Journal(pool: pool, clock: clock, foldersList: foldersList)
    }

    static func onOpenQueue<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            openQueue.async { continuation.resume(with: Result { try body() }) }
        }
    }

    private static func configuration() -> Configuration {
        var configuration = Configuration()
        configuration.label = "UndoKit.history"
        configuration.foreignKeysEnabled = true
        configuration.prepareDatabase { db in
            // Apple's SQLite implements fullfsync with F_BARRIERFSYNC (not F_FULLFSYNC): every
            // commit is ordered after the writes before it (our clones), and a power loss cannot
            // tear the WAL. Without it a commit issues a plain fsync, which neither orders writes
            // nor flushes the drive cache on Apple storage. Measured cost: about 0.4 ms per commit.
            try db.execute(sql: "PRAGMA fullfsync = ON; PRAGMA checkpoint_fullfsync = ON")
            if DurableSteps.isInstalled, !db.configuration.readonly {
                db.add(transactionObserver: CommitSteps(), extent: .databaseLifetime)
            }
        }
        return configuration
    }

    /// Opens a pool in WAL mode with our settings. GRDB sets synchronous = NORMAL (no flush at
    /// commit) when it enables WAL, after prepareDatabase: FULL is put back on the writer, the only
    /// connection that commits.
    static func makePool(_ path: String) throws -> DatabasePool {
        let pool = try DatabasePool(path: path, configuration: configuration())
        try pool.writeWithoutTransaction { try $0.execute(sql: "PRAGMA synchronous = FULL") }
        return pool
    }

    private static func openBlocking(at url: URL, migrator: DatabaseMigrator, check: String) throws -> DatabasePool {
        do {
            try NewHistory.removeLeftoversBlocking(in: url.deletingLastPathComponent())
            var info = stat()
            if lstat(url.path, &info) != 0 {
                guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                try NewHistory.createBlocking(at: url) { path in
                    let pool = try makePool(path)
                    try pool.write { try $0.execute(sql: "PRAGMA application_id = \(HistorySchema.applicationID)") }
                    try migrator.migrate(pool)
                    return pool
                }
            }
            try preflightBlocking(at: url, migrator: migrator, check: check)
            let pool = try makePool(url.path)
            try backUpBeforeMigrating(pool, at: url, migrator: migrator)
            try migrator.migrate(pool)
            try pool.write { db in
                try db.execute(sql: """
                    INSERT INTO meta (key, value) VALUES ('last_opened_by_version', ?)
                    ON CONFLICT (key) DO UPDATE SET value = excluded.value
                    """, arguments: [UndoKitInfo.version])
            }
            return pool
        } catch let error as DatabaseError where isCorruption(error) {
            throw OpenProblem.damaged(error.description)
        }
    }

    /// Read-only checks of an existing database file; see `open`. `check` is `quick_check` or
    /// `integrity_check`. A new history never reaches it unfinished (`NewHistory`): an empty file
    /// is refused like any file we did not make.
    static func preflightBlocking(at url: URL, migrator: DatabaseMigrator, check: String) throws {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // We never leave an empty file there (a new history is put in place whole).
        if info.st_size == 0 { throw OpenProblem.unrecognisedFiles([url.lastPathComponent]) }
        var configuration = Configuration()
        configuration.readonly = true
        configuration.label = "UndoKit.history.check"
        do {
            let queue = try DatabaseQueue(path: checkPath(url), configuration: configuration)
            defer { try? queue.close() }
            try queue.read { db in
                let applicationID = try Int32.fetchOne(db, sql: "PRAGMA application_id") ?? 0
                if applicationID != HistorySchema.applicationID {
                    let objects = try Int.fetchOne(db, sql: "SELECT count(*) FROM sqlite_master") ?? 0
                    if applicationID == 0 && objects == 0 { return }
                    throw OpenProblem.notOurDatabase(applicationID: applicationID)
                }
                if try migrator.hasBeenSuperseded(db) {
                    let version = try? String.fetchOne(db, sql: """
                        SELECT value FROM meta WHERE key = 'last_opened_by_version'
                        """)
                    throw OpenProblem.newerVersion(version)
                }
                let result = try String.fetchAll(db, sql: "PRAGMA \(check)")
                guard result == ["ok"] else {
                    throw OpenProblem.damaged("\(check): " + result.prefix(5).joined(separator: "; "))
                }
            }
        } catch let error as DatabaseError where isCorruption(error) {
            throw OpenProblem.damaged(error.description)
        }
    }

    /// The path the read-only check opens. A read-only connection cannot open a WAL database
    /// whose `-wal` and `-shm` files are gone (error 14: it cannot create the shared memory), as a
    /// new history has them after it is put in place (`NewHistory`). With no `-wal` (and no
    /// rollback `-journal`), every committed page is in the file itself, so it is read as
    /// immutable, which needs no shared memory and creates nothing. Otherwise it is opened as is.
    /// Measured with Apple's SQLite: URI file names are enabled, and closing keeps `-wal` and
    /// `-shm` (a persistent WAL), so a history that was opened before always takes the plain path.
    static func checkPath(_ url: URL) -> String {
        var info = stat()
        let sidecar = ["-wal", "-journal"].contains { lstat(url.path + $0, &info) == 0 || errno != ENOENT }
        guard !sidecar else { return url.path }
        var escaped = ""
        for character in url.path {
            switch character {
            case "%": escaped += "%25"
            case "?": escaped += "%3f"
            case "#": escaped += "%23"
            default: escaped.append(character)
            }
        }
        return "file:\(escaped)?immutable=1"
    }

    /// Whether an error from SQLite means the database file is damaged: `SQLITE_CORRUPT` or
    /// `SQLITE_NOTADB`. Other errors (I/O, permissions, a full disk) are not damage.
    public static func isCorruption(_ error: any Error) -> Bool {
        guard let error = error as? DatabaseError else { return false }
        return error.resultCode == .SQLITE_CORRUPT || error.resultCode == .SQLITE_NOTADB
    }

    private static func backUpBeforeMigrating(_ pool: DatabasePool, at url: URL, migrator: DatabaseMigrator) throws {
        let (applied, pending) = try pool.read { db -> (Set<String>, [String]) in
            let applied = try migrator.appliedIdentifiers(db)
            return (applied, migrator.migrations.filter { !applied.contains($0) })
        }
        guard !applied.isEmpty, let next = pending.first else { return }
        let backup = url.deletingLastPathComponent().appendingPathComponent("history.pre-\(next).sqlite")
        try copyDatabaseBlocking(from: pool, to: backup)
    }

    /// Copies a live database into a single self-contained file (rollback journal, no WAL files),
    /// written under a temporary name and renamed into place once complete.
    static func copyDatabaseBlocking(from pool: DatabasePool, to destination: URL) throws {
        let temporary = destination.appendingPathExtension("partial")
        try? FileManager.default.removeItem(at: temporary)
        do {
            let copy = try DatabaseQueue(path: temporary.path)
            try pool.backup(to: copy)
            let mode = try copy.writeWithoutTransaction { try String.fetchOne($0, sql: "PRAGMA journal_mode = DELETE") }
            guard mode == "delete" else { throw Problem.backupFailed("the copy stayed in \(mode ?? "unknown") journal mode") }
            try copy.close()
            // The copy took WAL mode from the source; switching it back to a rollback journal
            // checkpointed and removed its WAL, but can leave an unused shared-memory file.
            for suffix in ["-wal", "-shm"] { unlink(temporary.path + suffix) }
            guard rename(temporary.path, destination.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    /// Moves everything in the WAL into the database file, then closes it. The journal cannot be
    /// used afterwards. (GRDB closes the writer before the readers, so without the explicit
    /// checkpoint the last committed pages would stay in the WAL file.)
    public func close() async throws {
        let pool = pool
        try await Self.onOpenQueue {
            try pool.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }
            try pool.close()
        }
    }

    // MARK: - Folders

    /// Records a newly watched folder. `caseSensitive` describes the folder's volume
    /// (`PathKey.volumeIsCaseSensitive`). `ignoreRules` must parse (`IgnoreRules`); every folder
    /// starts with its own copy of the defaults.
    public func addFolder(path: String, caseSensitive: Bool, deviceUUID: String? = nil, rootInode: UInt64? = nil,
                          ignoreRules: String = IgnoreRules.defaultText) async throws -> Folder {
        guard path.hasPrefix("/"), path.count > 1 else { throw Problem.notAbsolute(path) }
        _ = try IgnoreRules(ignoreRules, caseSensitive: caseSensitive)
        let relative = String(path.dropFirst())
        let rootKey: String
        do { rootKey = try PathKey.key(for: relative, caseSensitive: caseSensitive) } catch let problem as PathKey.Problem {
            throw Problem.invalidPath(path, problem)
        }
        let uuid = UUID().uuidString
        let addedAt = DatabaseTime.nanoseconds(clock.now())
        let foldersList = foldersList
        return try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO folders (uuid, path, root_key, device_uuid, root_inode, case_sensitive, added_at,
                  ignore_rules)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [uuid, path, rootKey, deviceUUID, rootInode.map { Int64(bitPattern: $0) },
                                 caseSensitive, addedAt, ignoreRules])
            let folder = try Folder.fetchOne(db, sql: "SELECT * FROM folders WHERE id = ?",
                                             arguments: [db.lastInsertedRowID])!
            // Written inside the transaction: if the list cannot be written, the folder is not added.
            if let foldersList { try FolderList.write(try Self.folderListEntries(db), to: foldersList) }
            return folder
        }
    }

    /// Replaces a folder's ignore rules (which must parse) and rewrites the folder list.
    public func setIgnoreRules(_ text: String, folder: FolderID) async throws {
        let foldersList = foldersList
        try await pool.write { db in
            guard let caseSensitive = try Bool.fetchOne(db, sql: "SELECT case_sensitive FROM folders WHERE id = ?",
                                                        arguments: [folder]) else {
                throw Problem.unknownFolder(folder)
            }
            _ = try IgnoreRules(text, caseSensitive: caseSensitive)
            try db.execute(sql: "UPDATE folders SET ignore_rules = ? WHERE id = ?", arguments: [text, folder])
            if let foldersList { try FolderList.write(try Self.folderListEntries(db), to: foldersList) }
        }
    }

    /// Saves where watching a folder has got to: the last FSEvents event whose changes are recorded,
    /// and the volume UUID it belongs to (event IDs mean nothing on another volume or after the
    /// volume's event history was reset). A nil `lastEventID` means "rescan before trusting events".
    public func setEventState(folder: FolderID, lastEventID: UInt64?, deviceUUID: String?) async throws {
        try await pool.write { db in
            try db.execute(sql: "UPDATE folders SET last_event_id = ?, device_uuid = ? WHERE id = ?",
                           arguments: [lastEventID.map { Int64(bitPattern: $0) }, deviceUUID, folder])
            guard db.changesCount == 1 else { throw Problem.unknownFolder(folder) }
        }
    }

    /// Records which folder sits at a watched folder's path (its inode on the store's volume).
    public func setRootInode(folder: FolderID, _ inode: UInt64) async throws {
        try await pool.write { db in
            try db.execute(sql: "UPDATE folders SET root_inode = ? WHERE id = ?",
                           arguments: [Int64(bitPattern: inode), folder])
            guard db.changesCount == 1 else { throw Problem.unknownFolder(folder) }
        }
    }

    /// Every watched folder, in the order they were added. Unwatched folders whose history is still
    /// kept are not included.
    public func folders() async throws -> [Folder] {
        try await pool.read { try Folder.fetchAll($0, sql: "SELECT * FROM folders WHERE unwatched_at IS NULL ORDER BY id") }
    }

    /// The watched folders, as the folder list keeps them.
    static func folderListEntries(_ db: Database) throws -> [FolderList.Entry] {
        try Row.fetchAll(db, sql: "SELECT * FROM folders WHERE unwatched_at IS NULL ORDER BY id").map { row in
            FolderList.Entry(uuid: row["uuid"], path: row["path"], rootKey: row["root_key"],
                             deviceUUID: row["device_uuid"], caseSensitive: row["case_sensitive"],
                             addedAt: row["added_at"], ignoreRules: row["ignore_rules"])
        }
    }

    /// Adds folders from the folder list that the database does not have (same uuid), after a
    /// damaged database was replaced. Returns how many were added.
    func adoptFolders(from entries: [FolderList.Entry]) async throws -> Int {
        try await pool.write { db in
            var added = 0
            for entry in entries {
                try db.execute(sql: """
                    INSERT OR IGNORE INTO folders (uuid, path, root_key, device_uuid, case_sensitive, added_at,
                                                   ignore_rules)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [entry.uuid, entry.path, entry.rootKey, entry.deviceUUID,
                                     entry.caseSensitive, entry.addedAt, entry.ignoreRules])
                added += db.changesCount
            }
            return added
        }
    }

    // MARK: - Writing a snapshot
    //
    // A snapshot's row is committed only after its copies are complete and in their final place, and
    // the startup check deletes only what the database lists as in progress:
    //   1. `beginSnapshot`: commit a `pending_snapshots` row.
    //   2. Clone into `<store>/<folder uuid>/<snapshot uuid>.partial/` (`StoreFiles.makePartialDirectory`).
    //   3. Barrier, rename to `<snapshot uuid>`, barrier (`StoreFiles.publish`).
    //   4. `record`: insert the snapshot and its entries and delete the pending row, in one transaction.
    // A crash after 1-3 leaves a pending row: the startup check removes that snapshot's directories
    // and the row. After 4 nothing is pending.

    /// Step 1 of writing a snapshot of `folder` with copies: records it as in progress.
    public func beginSnapshot(folder: FolderID) async throws -> PendingSnapshot {
        let uuid = UUID().uuidString
        let startedAt = DatabaseTime.nanoseconds(clock.now())
        return try await pool.write { db in
            guard let folderUUID = try String.fetchOne(db, sql: "SELECT uuid FROM folders WHERE id = ?",
                                                       arguments: [folder]) else {
                throw Problem.unknownFolder(folder)
            }
            try db.execute(sql: "INSERT INTO pending_snapshots (uuid, folder_id, started_at) VALUES (?, ?, ?)",
                           arguments: [uuid, folder, startedAt])
            return PendingSnapshot(uuid: uuid, folderID: folder, folderUUID: folderUUID)
        }
    }

    /// Drops a snapshot begun with `beginSnapshot` that will not be recorded. Call only after its
    /// directories are removed from the store; if this is never called, the startup check removes them.
    public func cancelSnapshot(_ pending: PendingSnapshot) async throws {
        try await pool.write { db in
            try db.execute(sql: """
                DELETE FROM pending_snapshots WHERE uuid = ?
                  AND NOT EXISTS (SELECT 1 FROM snapshots WHERE uuid = ?)
                """, arguments: [pending.uuid, pending.uuid])
        }
    }

    /// Whether the snapshot with this uuid was recorded.
    func isRecorded(_ pending: PendingSnapshot) async throws -> Bool {
        try await pool.read {
            try Bool.fetchOne($0, sql: "SELECT EXISTS (SELECT 1 FROM snapshots WHERE uuid = ?)", arguments: [pending.uuid]) ?? false
        }
    }

    /// Snapshots begun but not recorded.
    public func pendingSnapshots() async throws -> [PendingSnapshot] {
        try await pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT p.uuid, p.folder_id, f.uuid AS folder_uuid FROM pending_snapshots p
                JOIN folders f ON f.id = p.folder_id ORDER BY p.started_at
                """).map { PendingSnapshot(uuid: $0["uuid"], folderID: $0["folder_id"], folderUUID: $0["folder_uuid"]) }
        }
    }

    public func folder(_ id: FolderID) async throws -> Folder? {
        try await pool.read { try Folder.fetchOne($0, sql: "SELECT * FROM folders WHERE id = ?", arguments: [id]) }
    }

    // MARK: - Recording

    /// Records a snapshot and its entries in one transaction. Each entry supersedes the path's
    /// previous entry (its `superseded_at` becomes this snapshot's time). Snapshot times never go
    /// backwards, even if the wall clock does, so snapshot ids and times have the same order.
    /// For a snapshot begun with `beginSnapshot` (same uuid), this is step 4: its pending row is
    /// deleted in the same transaction.
    @discardableResult
    public func record(_ draft: SnapshotDraft) async throws -> Snapshot {
        try Self.validate(draft)
        let clock = clock
        let approximatePaths: String? = draft.approximatePaths.isEmpty
            ? nil : String(decoding: try JSONEncoder().encode(draft.approximatePaths), as: UTF8.self)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let approximateReasons: String? = draft.approximateReasons.isEmpty ? nil : String(
            decoding: try encoder.encode(draft.approximateReasons.mapValues { $0.map(\.rawValue) }), as: UTF8.self)
        return try await pool.write { db in
            var caseSensitive = false
            if let folderID = draft.folderID {
                guard let folder = try Folder.fetchOne(db, sql: "SELECT * FROM folders WHERE id = ?",
                                                       arguments: [folderID]) else {
                    throw Problem.unknownFolder(folderID)
                }
                caseSensitive = folder.caseSensitive
            }
            var keys = Set<String>()
            let keyed = try draft.entries.map { entry in
                let key = try PathKey.key(for: entry.relativePath, caseSensitive: caseSensitive)
                guard keys.insert(key).inserted else { throw Problem.duplicatePath(entry.relativePath) }
                return (entry, key)
            }

            let latest = try Int64.fetchOne(db, sql: "SELECT max(created_at) FROM snapshots") ?? .min
            let createdAt = max(DatabaseTime.nanoseconds(clock.now()), latest)
            try db.execute(sql: """
                INSERT INTO snapshots (uuid, folder_id, created_at, trigger, label, session_id, agent, approximate,
                  approximate_paths, prompt_id, approximate_reasons, approximate_reason)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [draft.uuid, draft.folderID, createdAt, draft.trigger.rawValue,
                                 draft.label, draft.sessionID, draft.agent, draft.approximate,
                                 approximatePaths, draft.promptID, approximateReasons, draft.approximateReason?.rawValue])
            let snapshotID = db.lastInsertedRowID
            try db.execute(sql: "DELETE FROM pending_snapshots WHERE uuid = ?", arguments: [draft.uuid])
            if let restore = draft.finishesRestore {
                try db.execute(sql: "DELETE FROM pending_restores WHERE uuid = ?", arguments: [restore])
            }
            if let eventID = draft.lastEventID, let folderID = draft.folderID {
                try db.execute(sql: "UPDATE folders SET last_event_id = ? WHERE id = ?",
                               arguments: [Int64(bitPattern: eventID), folderID])
            }

            let supersede = try db.cachedStatement(sql: """
                UPDATE entries SET superseded_at = ?
                WHERE folder_id = ? AND path_key = ? AND superseded_at IS NULL
                """)
            let insert = try db.cachedStatement(sql: """
                INSERT INTO entries (snapshot_id, folder_id, rel_path, path_key, kind, moved_from, moved_to,
                  inode, size, mode, bsd_flags, mtime_sec, mtime_nsec, btime_sec, btime_nsec,
                  ctime_sec, ctime_nsec, link_target, stored_path, issue)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            for (entry, key) in keyed {
                try supersede.execute(arguments: [createdAt, draft.folderID, key])
                var arguments: [(any DatabaseValueConvertible)?] = [
                    snapshotID, draft.folderID, entry.relativePath, key, entry.kind.rawValue,
                    entry.movedFrom, entry.movedTo, entry.inode.map { Int64(bitPattern: $0) }, entry.size,
                    entry.mode.map { Int64($0) }, entry.bsdFlags.map { Int64($0) },
                ]
                for time in [entry.mtime, entry.btime, entry.ctime] {
                    arguments.append(time?.seconds)
                    arguments.append(time?.nanoseconds)
                }
                arguments += [entry.linkTarget, entry.storedPath, entry.issue?.rawValue]
                try insert.execute(arguments: StatementArguments(arguments))
            }
            return try Snapshot.fetchOne(db, sql: "SELECT * FROM snapshots WHERE id = ?", arguments: [snapshotID])!
        }
    }

    private static func validate(_ draft: SnapshotDraft) throws {
        if draft.folderID == nil, !draft.entries.isEmpty || draft.lastEventID != nil {
            throw Problem.invalidEntry("entries need a folder")
        }
        if !draft.approximatePaths.isEmpty && (draft.folderID == nil || !draft.approximate) {
            throw Problem.invalidEntry("approximate paths need a folder and an approximate snapshot")
        }
        for path in draft.approximatePaths {
            do { _ = try PathKey.components(of: path) } catch let problem as PathKey.Problem {
                throw Problem.invalidPath(path, problem)
            }
        }
        for entry in draft.entries {
            for path in [entry.relativePath, entry.movedFrom, entry.movedTo].compactMap({ $0 }) {
                do { _ = try PathKey.components(of: path) } catch let problem as PathKey.Problem {
                    throw Problem.invalidPath(path, problem)
                }
            }
            if entry.kind == .deleted {
                if entry.storedPath != nil { throw Problem.invalidEntry("deleted entry with a copy: \(entry.relativePath)") }
                if entry.movedFrom != nil { throw Problem.invalidEntry("deleted entry with movedFrom: \(entry.relativePath)") }
            } else if entry.movedTo != nil {
                throw Problem.invalidEntry("movedTo on a present entry: \(entry.relativePath)")
            }
            if let stored = entry.storedPath {
                do { _ = try PathKey.components(of: stored) } catch {
                    throw Problem.invalidStoredPath(stored)
                }
            }
        }
    }

    // MARK: - Queries

    public func snapshot(_ id: SnapshotID) async throws -> Snapshot? {
        try await pool.read { try Snapshot.fetchOne($0, sql: "SELECT * FROM snapshots WHERE id = ?", arguments: [id]) }
    }

    /// The folder's newest snapshot taken at or before `date`: the state at `date`.
    public func snapshot(at date: Date, folder: FolderID) async throws -> Snapshot? {
        let query = HistoryQuery.snapshotAt(folder: folder, time: DatabaseTime.nanoseconds(date))
        return try await pool.read { try Snapshot.fetchOne($0, sql: query.sql, arguments: query.arguments) }
    }

    /// The newest entry for `relativePath` at or before snapshot `snapshot`: what the path was then
    /// (a `deleted` entry, or nil, means it did not exist).
    public func entry(_ relativePath: String, folder: FolderID, at snapshot: SnapshotID) async throws -> Entry? {
        try await pool.read { db in
            let key = try Self.key(relativePath, folder: folder, db)
            let query = HistoryQuery.entryAt(folder: folder, key: key, snapshot: snapshot)
            return try Entry.fetchOne(db, sql: query.sql, arguments: query.arguments)
        }
    }

    /// Everything that existed below `directory` (the whole folder if nil) at snapshot `snapshot`:
    /// the newest entry of each path, without paths that were deleted by then. Ordered by key.
    public func tree(folder: FolderID, at snapshot: SnapshotID, under directory: String? = nil) async throws -> [Entry] {
        try await pool.read { db in
            let range = try directory.map { PathKey.descendantRange(ofDirectoryKey: try Self.key($0, folder: folder, db)) }
            let query = HistoryQuery.tree(folder: folder, snapshot: snapshot, range: range)
            return try Entry.fetchAll(db, sql: query.sql, arguments: query.arguments)
        }
    }

    /// The newest entry of each path at and below each of `roots` (relative paths; nil means the whole
    /// folder), including paths whose newest entry is `deleted`, keyed by path key. What the history
    /// says is there now, for comparing with the disk.
    func currentEntries(folder: FolderID, roots: [String]?) async throws -> [String: Entry] {
        try await pool.read { db in
            var result: [String: Entry] = [:]
            func add(_ entries: [Entry]) { for entry in entries { result[entry.pathKey] = entry } }
            guard let roots else {
                add(try Entry.fetchAll(db, sql: """
                    SELECT *, max(snapshot_id) FROM entries WHERE folder_id = ? GROUP BY path_key
                    """, arguments: [folder]))
                return result
            }
            for root in roots {
                let key = try Self.key(root, folder: folder, db)
                let range = PathKey.descendantRange(ofDirectoryKey: key)
                add(try Entry.fetchAll(db, sql: """
                    SELECT *, max(snapshot_id) FROM entries
                    WHERE folder_id = ? AND (path_key = ? OR (path_key >= ? AND path_key < ?))
                    GROUP BY path_key
                    """, arguments: [folder, key, range.lower, range.upper]))
            }
            return result
        }
    }

    /// Every entry recorded in snapshots of an agent session ("undo this agent run"), oldest first.
    public func changes(inSession sessionID: String) async throws -> [Entry] {
        let query = HistoryQuery.session(sessionID)
        return try await pool.read { try Entry.fetchAll($0, sql: query.sql, arguments: query.arguments) }
    }

    static func key(_ relativePath: String, folder: FolderID, _ db: Database) throws -> String {
        guard let caseSensitive = try Bool.fetchOne(db, sql: "SELECT case_sensitive FROM folders WHERE id = ?",
                                                    arguments: [folder]) else {
            throw Problem.unknownFolder(folder)
        }
        do { return try PathKey.key(for: relativePath, caseSensitive: caseSensitive) } catch let problem as PathKey.Problem {
            throw Problem.invalidPath(relativePath, problem)
        }
    }

    // MARK: - Retention

    /// The oldest time that can be restored now under `tier`.
    public func restorableSince(tier: LicenseTier, policy: RetentionPolicy = .standard) -> Date {
        policy.restorableSince(clock.now(), tier: tier)
    }

    /// Removes history older than the retention window of `tier`, in one transaction:
    /// - entries whose path changed again before the cutoff (`superseded_at < cutoff`): they are
    ///   only needed to restore a time before the cutoff. A path's current entry has no
    ///   `superseded_at`, so the latest version of an existing file is never removed (safety rule 2);
    /// - "deleted" entries from before the cutoff that no longer follow any entry, and empty
    ///   snapshots from before the cutoff.
    /// A store copy is listed as deletable (and recorded in `pending_deletions`) only once no entry
    /// refers to it, since a renamed folder's entries share their copies with the old path's entries.
    ///
    /// `tier` must be the license state after any grace period: a Pro user's 8-30 day old history is
    /// gone for good once this runs with `.free`.
    public func prune(tier: LicenseTier, policy: RetentionPolicy = .standard) async throws -> PruneResult {
        let cutoffDate = policy.restorableSince(clock.now(), tier: tier)
        let cutoff = DatabaseTime.nanoseconds(cutoffDate)
        return try await pool.write { db in
            let removed = try Row.fetchAll(db, sql: HistoryQuery.pruneEntries(cutoff: cutoff).sql,
                                           arguments: [cutoff])
            var removedEntries = removed.count

            var keys = Set<[String]>()
            var storedPaths = Set<String>()
            for row in removed {
                keys.insert([String(row["folder_id"] as Int64), row["path_key"]])
                if let stored: String = row["stored_path"] { storedPaths.insert(stored) }
            }
            // A "deleted" entry that no longer follows anything says nothing restorable.
            let orphanTombstone = try db.cachedStatement(sql: """
                DELETE FROM entries
                WHERE folder_id = ? AND path_key = ? AND superseded_at IS NULL AND kind = 'deleted'
                  AND snapshot_id IN (SELECT id FROM snapshots WHERE created_at < ?)
                  AND NOT EXISTS (SELECT 1 FROM entries AS other
                                  WHERE other.folder_id = entries.folder_id AND other.path_key = entries.path_key
                                    AND other.id <> entries.id)
                """)
            for key in keys {
                try orphanTombstone.execute(arguments: [Int64(key[0])!, key[1], cutoff])
                removedEntries += db.changesCount
            }

            try db.execute(sql: """
                DELETE FROM snapshots WHERE created_at < ?
                  AND NOT EXISTS (SELECT 1 FROM entries WHERE entries.snapshot_id = snapshots.id)
                """, arguments: [cutoff])
            let removedSnapshots = db.changesCount
            // A session whose last event is before the cutoff and none of whose snapshots is left.
            try db.execute(sql: """
                DELETE FROM sessions WHERE last_event_at < ?
                  AND NOT EXISTS (SELECT 1 FROM snapshots WHERE snapshots.session_id = sessions.session_id)
                """, arguments: [cutoff])

            // An unwatched folder whose history has all expired is forgotten (its gaps with it).
            let forgotten = try String.fetchAll(db, sql: """
                DELETE FROM folders WHERE unwatched_at IS NOT NULL AND unwatched_at < ?
                  AND NOT EXISTS (SELECT 1 FROM entries WHERE entries.folder_id = folders.id)
                  AND NOT EXISTS (SELECT 1 FROM snapshots WHERE snapshots.folder_id = folders.id)
                  AND NOT EXISTS (SELECT 1 FROM pending_snapshots p WHERE p.folder_id = folders.id)
                  AND NOT EXISTS (SELECT 1 FROM pending_restores p WHERE p.folder_id = folders.id)
                RETURNING uuid
                """, arguments: [cutoff])

            let referenced = try db.cachedStatement(sql: HistoryQuery.storedPathReferenced("").sql)
            let queue = try db.cachedStatement(sql: """
                INSERT OR IGNORE INTO pending_deletions (stored_path, queued_at) VALUES (?, ?)
                """)
            var deletable: [String] = []
            let now = DatabaseTime.nanoseconds(clock.now())
            for path in storedPaths.sorted() where try Bool.fetchOne(referenced, arguments: [path]) != true {
                try queue.execute(arguments: [path, now])
                deletable.append(path)
            }
            return PruneResult(cutoff: cutoffDate, removedEntries: removedEntries,
                               removedSnapshots: removedSnapshots, deletableStoredPaths: deletable,
                               forgottenFolders: forgotten.sorted())
        }
    }

    /// Store copies waiting to be deleted.
    public func pendingDeletions() async throws -> [String] {
        try await pool.read { try String.fetchAll($0, sql: "SELECT stored_path FROM pending_deletions ORDER BY stored_path") }
    }

    /// Call after the copies are gone from the store.
    public func finishDeletions(_ storedPaths: [String]) async throws {
        try await pool.write { db in
            let statement = try db.cachedStatement(sql: "DELETE FROM pending_deletions WHERE stored_path = ?")
            for path in storedPaths { try statement.execute(arguments: [path]) }
        }
    }

    // MARK: - Alerts

    /// Alerts the user has not dismissed, oldest first.
    public func activeAlerts() async throws -> [Alert] {
        try await pool.read {
            try Alert.fetchAll($0, sql: "SELECT * FROM alerts WHERE dismissed_at IS NULL ORDER BY id")
        }
    }

    public func dismissAlert(_ id: Int64) async throws {
        let now = DatabaseTime.nanoseconds(clock.now())
        try await pool.write { try $0.execute(sql: "UPDATE alerts SET dismissed_at = ? WHERE id = ?", arguments: [now, id]) }
    }

    /// Raises an alert of `kind`, or updates the details of the one already showing, so a problem
    /// found at every start is one alert, not one per start.
    func raiseAlert(_ kind: AlertKind, details: [String: any Sendable]) async throws {
        let detail = String(decoding: try JSONSerialization.data(withJSONObject: details, options: [.sortedKeys]),
                            as: UTF8.self)
        let now = DatabaseTime.nanoseconds(clock.now())
        try await pool.write { db in
            try db.execute(sql: "UPDATE alerts SET detail = ? WHERE kind = ? AND dismissed_at IS NULL",
                           arguments: [detail, kind.rawValue])
            if db.changesCount == 0 {
                try db.execute(sql: "INSERT INTO alerts (kind, created_at, detail) VALUES (?, ?, ?)",
                               arguments: [kind.rawValue, now, detail])
            }
        }
    }

    // MARK: - Integrity and backups

    /// `PRAGMA integrity_check`: `["ok"]` when the database is sound. The full check reads every page;
    /// run it when idle (weekly). Opening runs the faster `quick_check`.
    public func integrityCheck() async throws -> [String] {
        try await pool.read { try String.fetchAll($0, sql: "PRAGMA integrity_check") }
    }

    /// Writes a backup to `directory` as `history-<UTC time>.sqlite` (one self-contained file),
    /// checks it with `integrity_check`, and keeps only the newest `keep` backups. A backup that fails
    /// its check is deleted and the error thrown; older backups are then left alone.
    @discardableResult
    public func makeBackup(in directory: URL, keep: Int = 3) async throws -> URL {
        precondition(keep >= 1)
        let pool = pool
        let destination = directory.appendingPathComponent(HistoryBackups.fileName(for: clock.now()))
        return try await Self.onOpenQueue {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Self.copyDatabaseBlocking(from: pool, to: destination)
            do {
                try Self.preflightBlocking(at: destination, migrator: HistorySchema.migrator, check: "integrity_check")
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
            for old in try HistoryBackups.list(in: directory).dropFirst(keep) {
                try FileManager.default.removeItem(at: old.url)
            }
            return destination
        }
    }

    // MARK: - Testing

    /// `EXPLAIN QUERY PLAN` lines for a query, to check it uses its index.
    func queryPlan(_ query: HistoryQuery) async throws -> [String] {
        try await pool.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + query.sql, arguments: query.arguments)
                .map { $0["detail"] as String }
        }
    }

    /// Runs `body` with read access, for tests that check pragmas or queue use.
    func withReader<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await pool.read(body)
    }

    func withWriter<T: Sendable>(_ body: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await pool.writeWithoutTransaction(body)
    }
}

/// The queries restore and cleanup depend on, in one place so tests can check their query plans.
enum HistoryQuery {
    case snapshotAt(folder: FolderID, time: Int64)
    case entryAt(folder: FolderID, key: String, snapshot: SnapshotID)
    case tree(folder: FolderID, snapshot: SnapshotID, range: (lower: String, upper: String)?)
    case session(String)
    case pruneEntries(cutoff: Int64)
    case storedPathReferenced(String)

    var sql: String {
        switch self {
        case .snapshotAt:
            """
            SELECT * FROM snapshots WHERE folder_id = ? AND created_at <= ?
            ORDER BY created_at DESC, id DESC LIMIT 1
            """
        case .entryAt:
            """
            SELECT * FROM entries WHERE folder_id = ? AND path_key = ? AND snapshot_id <= ?
            ORDER BY snapshot_id DESC LIMIT 1
            """
        case .tree(_, _, let range):
            // SQLite returns the other columns from the row holding max(snapshot_id).
            """
            SELECT * FROM (
              SELECT *, max(snapshot_id) AS newest FROM entries
              WHERE folder_id = ? \(range == nil ? "" : "AND path_key >= ? AND path_key < ?") AND snapshot_id <= ?
              GROUP BY path_key)
            WHERE kind <> 'deleted' ORDER BY path_key
            """
        case .session:
            """
            SELECT entries.* FROM snapshots JOIN entries ON entries.snapshot_id = snapshots.id
            WHERE snapshots.session_id = ? ORDER BY snapshots.id, entries.path_key
            """
        case .pruneEntries:
            "DELETE FROM entries WHERE superseded_at < ? RETURNING folder_id, path_key, stored_path"
        case .storedPathReferenced:
            "SELECT EXISTS (SELECT 1 FROM entries WHERE stored_path = ?)"
        }
    }

    var arguments: StatementArguments {
        switch self {
        case .snapshotAt(let folder, let time): [folder, time]
        case .entryAt(let folder, let key, let snapshot): [folder, key, snapshot]
        case .tree(let folder, let snapshot, let range):
            if let range { [folder, range.lower, range.upper, snapshot] } else { [folder, snapshot] }
        case .session(let id): [id]
        case .pruneEntries(let cutoff): [cutoff]
        case .storedPathReferenced(let path): [path]
        }
    }
}
