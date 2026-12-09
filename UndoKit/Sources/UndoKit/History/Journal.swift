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

        public var description: String {
            switch self {
            case .unknownFolder(let id): "no watched folder with id \(id)"
            case .notAbsolute(let path): "folder path is not absolute: \(path)"
            case .invalidPath(let path, let problem): "\(problem): \(path)"
            case .duplicatePath(let path): "path appears twice in one snapshot: \(path)"
            case .invalidEntry(let reason): "invalid entry: \(reason)"
            case .invalidStoredPath(let path): "stored path must be relative to the store: \(path)"
            }
        }
    }

    let pool: DatabasePool
    private let clock: any WallClock

    private static let openQueue = DispatchQueue(label: "UndoKit.Journal.open")

    private init(pool: DatabasePool, clock: any WallClock) {
        self.pool = pool
        self.clock = clock
    }

    /// Opens (creating if needed) and migrates the database at `url`.
    public static func open(at url: URL, clock: any WallClock) async throws -> Journal {
        let pool = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<DatabasePool, Error>) in
            openQueue.async { continuation.resume(with: Result { try openBlocking(at: url) }) }
        }
        return Journal(pool: pool, clock: clock)
    }

    private static func openBlocking(at url: URL) throws -> DatabasePool {
        var configuration = Configuration()
        configuration.label = "UndoKit.history"
        configuration.foreignKeysEnabled = true
        configuration.prepareDatabase { db in
            // Apple's SQLite implements fullfsync with F_BARRIERFSYNC (not F_FULLFSYNC): every commit
            // is ordered after the writes before it (our clones), and a power loss cannot tear the
            // WAL. Without it a commit issues a plain fsync, which neither orders writes nor flushes
            // the drive cache on Apple storage. Measured cost: about 0.4 ms per commit.
            try db.execute(sql: "PRAGMA fullfsync = ON; PRAGMA checkpoint_fullfsync = ON")
        }
        let pool = try DatabasePool(path: url.path, configuration: configuration)
        // GRDB sets synchronous = NORMAL (no flush at commit) when it enables WAL, after
        // prepareDatabase: put FULL back on the writer, the only connection that commits.
        try pool.writeWithoutTransaction { try $0.execute(sql: "PRAGMA synchronous = FULL") }
        try HistorySchema.migrator.migrate(pool)
        return pool
    }

    // MARK: - Folders

    /// Records a newly watched folder. `caseSensitive` describes the folder's volume
    /// (`PathKey.volumeIsCaseSensitive`).
    public func addFolder(path: String, caseSensitive: Bool, deviceUUID: String? = nil) async throws -> Folder {
        guard path.hasPrefix("/"), path.count > 1 else { throw Problem.notAbsolute(path) }
        let relative = String(path.dropFirst())
        let rootKey: String
        do { rootKey = try PathKey.key(for: relative, caseSensitive: caseSensitive) } catch let problem as PathKey.Problem {
            throw Problem.invalidPath(path, problem)
        }
        let uuid = UUID().uuidString
        let addedAt = DatabaseTime.nanoseconds(clock.now())
        return try await pool.write { db in
            try db.execute(sql: """
                INSERT INTO folders (uuid, path, root_key, device_uuid, case_sensitive, added_at)
                VALUES (?, ?, ?, ?, ?, ?)
                """, arguments: [uuid, path, rootKey, deviceUUID, caseSensitive, addedAt])
            return try Folder.fetchOne(db, sql: "SELECT * FROM folders WHERE id = ?",
                                       arguments: [db.lastInsertedRowID])!
        }
    }

    public func folder(_ id: FolderID) async throws -> Folder? {
        try await pool.read { try Folder.fetchOne($0, sql: "SELECT * FROM folders WHERE id = ?", arguments: [id]) }
    }

    // MARK: - Recording

    /// Records a snapshot and its entries in one transaction. Each entry supersedes the path's
    /// previous entry (its `superseded_at` becomes this snapshot's time). Snapshot times never go
    /// backwards, even if the wall clock does, so snapshot ids and times have the same order.
    @discardableResult
    public func record(_ draft: SnapshotDraft) async throws -> Snapshot {
        try Self.validate(draft)
        let clock = clock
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
                INSERT INTO snapshots (uuid, folder_id, created_at, trigger, label, session_id, agent)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """, arguments: [draft.uuid, draft.folderID, createdAt, draft.trigger.rawValue,
                                 draft.label, draft.sessionID, draft.agent])
            let snapshotID = db.lastInsertedRowID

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
        if draft.folderID == nil, !draft.entries.isEmpty {
            throw Problem.invalidEntry("entries need a folder")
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

    /// Every entry recorded in snapshots of an agent session ("undo this agent run"), oldest first.
    public func changes(inSession sessionID: String) async throws -> [Entry] {
        let query = HistoryQuery.session(sessionID)
        return try await pool.read { try Entry.fetchAll($0, sql: query.sql, arguments: query.arguments) }
    }

    private static func key(_ relativePath: String, folder: FolderID, _ db: Database) throws -> String {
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
                               removedSnapshots: removedSnapshots, deletableStoredPaths: deletable)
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
