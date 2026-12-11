import Foundation
import GRDB

/// Unwatching a folder, watching it again, and listing what was recorded.
extension Folder {
    /// The innermost of `folders` that is `path` or contains it, compared as each folder's volume
    /// compares names (`PathKey`). `path` is absolute.
    static func innermost(containing path: String, in folders: [Folder]) throws -> Folder? {
        guard path.hasPrefix("/") else { return nil }
        var best: (folder: Folder, length: Int)?
        for folder in folders {
            let folderKey = try PathKey.key(for: String(folder.path.dropFirst()), caseSensitive: folder.caseSensitive)
            guard let pathKey = try? PathKey.key(for: String(path.dropFirst()), caseSensitive: folder.caseSensitive)
            else { continue }
            if pathKey == folderKey || pathKey.hasPrefix(folderKey + "/"), folderKey.count > (best?.length ?? -1) {
                best = (folder, folderKey.count)
            }
        }
        return best?.folder
    }
}

extension Journal {
    /// Stops recording `folder` and lets its history expire: every current entry is superseded now,
    /// so the normal retention removes it all once the window has passed (the folder itself is then
    /// forgotten by `prune`). Until then, watching the same folder again reattaches it
    /// (`reattach`). The folder list no longer includes it. Returns the unwatch time.
    @discardableResult
    public func unwatch(_ folder: FolderID) async throws -> Date {
        let now = DatabaseTime.nanoseconds(clock.now())
        let foldersList = self.foldersList
        return try await pool.write { db in
            guard try Bool.fetchOne(db, sql: "SELECT unwatched_at IS NULL FROM folders WHERE id = ?",
                                    arguments: [folder]) == true else {
                throw Problem.unknownFolder(folder)
            }
            // Later than every snapshot, so the entries this supersedes are exactly those with
            // `superseded_at` = `unwatched_at` (reattaching makes them current again).
            let latest = try Int64.fetchOne(db, sql: "SELECT max(created_at) FROM snapshots") ?? .min
            let time = max(now, latest &+ 1)
            try db.execute(sql: "UPDATE entries SET superseded_at = ? WHERE folder_id = ? AND superseded_at IS NULL",
                           arguments: [time, folder])
            try db.execute(sql: "UPDATE folders SET unwatched_at = ? WHERE id = ?", arguments: [time, folder])
            if let foldersList { try FolderList.write(try Self.folderListEntries(db), to: foldersList) }
            return DatabaseTime.date(time)
        }
    }

    /// An unwatched folder that is the directory with `rootInode` on the store's volume and whose
    /// history is not yet expired, if any (the most recently unwatched).
    public func unwatchedFolder(rootInode: UInt64) async throws -> Folder? {
        try await pool.read { db in
            try Folder.fetchOne(db, sql: """
                SELECT * FROM folders f
                WHERE unwatched_at IS NOT NULL AND root_inode = ?
                  AND EXISTS (SELECT 1 FROM entries e WHERE e.folder_id = f.id AND e.superseded_at = f.unwatched_at)
                ORDER BY unwatched_at DESC LIMIT 1
                """, arguments: [Int64(bitPattern: rootInode)])
        }
    }

    /// Watches an unwatched folder again, at `path` (it may have moved): the entries its unwatch
    /// superseded become current again, the time it was not watched is recorded as an `unwatched`
    /// gap for it, and its saved event ID is cleared so watching starts with a full comparison.
    public func reattach(_ folder: FolderID, path: String, deviceUUID: String?) async throws -> Folder {
        guard path.hasPrefix("/"), path.count > 1 else { throw Problem.notAbsolute(path) }
        let now = DatabaseTime.nanoseconds(clock.now())
        let foldersList = self.foldersList
        return try await pool.write { db in
            guard let old = try Folder.fetchOne(db, sql: "SELECT * FROM folders WHERE id = ?", arguments: [folder]),
                  let unwatchedAt = old.unwatchedAt
            else { throw Problem.unknownFolder(folder) }
            let unwatched = DatabaseTime.nanoseconds(unwatchedAt)
            let rootKey: String
            do {
                rootKey = try PathKey.key(for: String(path.dropFirst()), caseSensitive: old.caseSensitive)
            } catch let problem as PathKey.Problem {
                throw Problem.invalidPath(path, problem)
            }
            try db.execute(sql: "UPDATE entries SET superseded_at = NULL WHERE folder_id = ? AND superseded_at = ?",
                           arguments: [folder, unwatched])
            try db.execute(sql: "INSERT INTO gaps (started_at, ended_at, kind, folder_id) VALUES (?, ?, 'unwatched', ?)",
                           arguments: [unwatched, max(now, unwatched), folder])
            try db.execute(sql: """
                UPDATE folders SET unwatched_at = NULL, path = ?, root_key = ?, device_uuid = ?, last_event_id = NULL
                WHERE id = ?
                """, arguments: [path, rootKey, deviceUUID, folder])
            if let foldersList { try FolderList.write(try Self.folderListEntries(db), to: foldersList) }
            return try Folder.fetchOne(db, sql: "SELECT * FROM folders WHERE id = ?", arguments: [folder])!
        }
    }

    /// The folder's snapshots between `since` and `until` (inclusive), newest first, at most `limit`.
    /// The recorded versions of one path (relative to the folder), newest first, with the time of
    /// each version's snapshot.
    public func versions(of relativePath: String, folder: FolderID, limit: Int = 200) async throws
        -> [(entry: Entry, time: Date)]
    {
        try await pool.read { db in
            let key = try Self.key(relativePath, folder: folder, db)
            let rows = try Row.fetchAll(db, sql: """
                SELECT entries.*, snapshots.created_at AS snapshot_time FROM entries
                JOIN snapshots ON snapshots.id = entries.snapshot_id
                WHERE entries.folder_id = ? AND entries.path_key = ?
                ORDER BY entries.snapshot_id DESC LIMIT ?
                """, arguments: [folder, key, limit])
            return try rows.map { (try Entry(row: $0), DatabaseTime.date($0["snapshot_time"])) }
        }
    }

    public func snapshots(folder: FolderID, since: Date? = nil, until: Date? = nil, limit: Int = 200) async throws
        -> [Snapshot]
    {
        let lower = since.map(DatabaseTime.nanoseconds) ?? .min
        let upper = until.map(DatabaseTime.nanoseconds) ?? .max
        return try await pool.read { db in
            try Snapshot.fetchAll(db, sql: """
                SELECT * FROM snapshots WHERE folder_id = ? AND created_at >= ? AND created_at <= ?
                ORDER BY created_at DESC, id DESC LIMIT ?
                """, arguments: [folder, lower, upper, limit])
        }
    }

    /// The time of the newest snapshot recorded for any folder, nil if none.
    public func lastSnapshotTime() async throws -> Date? {
        try await pool.read { db in
            try Int64.fetchOne(db, sql: "SELECT max(created_at) FROM snapshots").map(DatabaseTime.date)
        }
    }

    /// Whether anything was recorded for the folder yet (its baseline may have been interrupted).
    public func hasSnapshots(folder: FolderID) async throws -> Bool {
        try await pool.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM snapshots WHERE folder_id = ?)",
                              arguments: [folder]) ?? false
        }
    }
}
