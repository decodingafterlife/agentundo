import Foundation
import GRDB

/// The startup check of the store against the history.
///
/// Only what the database lists as in progress is ever deleted: directories of snapshots in
/// `pending_snapshots` and copies in `pending_deletions` that no entry refers to. Anything else in the
/// store that the history does not know is kept and reported with the space it uses, so an empty or
/// replaced database can never make the agent wipe the store.
extension Journal {
    /// Runs the startup check: removes leftovers of interrupted snapshots, finishes interrupted
    /// deletions, flags entries whose snapshot directory is missing (`missing_copy`), and reports
    /// unrecognised store contents. Raises an alert for missing copies and for unrecognised data.
    ///
    /// With `checkEveryCopy`, also checks each copy an entry refers to and flags the missing ones:
    /// required right after a recovery from a backup, whose entries can refer to copies cleanup
    /// deleted after the backup was taken, before any restore relies on them.
    public func checkStore(_ layout: StoreLayout, checkEveryCopy: Bool = false) async throws -> StoreReport {
        var report = StoreReport()
        report.removedIncompleteSnapshots = try await removeInterruptedSnapshots(layout)
        let deletions = try await completePendingDeletions(layout)
        report.deletedCopies = deletions.deleted
        report.keptReferencedCopies = deletions.kept
        let scan = try await scanStore(layout)
        report.missingDirectories = scan.missing
        report.unrecognised = scan.unrecognised
        report.entriesMarkedMissing = try await markMissing(scan.missing)
        if checkEveryCopy {
            let copies = try await checkCopies(layout)
            report.missingCopies = copies.missing + copies.damaged
            report.entriesMarkedMissing += copies.marked
        }

        if !report.unrecognised.isEmpty {
            try await raiseAlert(.unrecognisedStoreData, details: [
                "items": report.unrecognised.count,
                "bytes": report.unrecognisedBytes,
                "paths": report.unrecognised.prefix(20).map(\.path),
            ])
        }
        if !report.missingDirectories.isEmpty || !report.missingCopies.isEmpty {
            try await raiseAlert(.missingCopies, details: [
                "directories": report.missingDirectories.count,
                "copies": report.missingCopies.count,
                "entries": report.entriesMarkedMissing,
            ])
        }
        return report
    }

    /// Removes the directories of snapshots that were begun but never recorded, then their rows.
    /// Directories are removed before rows, so a crash in between only repeats the removal.
    private func removeInterruptedSnapshots(_ layout: StoreLayout) async throws -> [String] {
        let pending = try await pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT p.uuid, f.uuid AS folder_uuid, p.folder_id,
                       EXISTS (SELECT 1 FROM snapshots s WHERE s.uuid = p.uuid) AS committed
                FROM pending_snapshots p JOIN folders f ON f.id = p.folder_id
                """).map { row in
                (PendingSnapshot(uuid: row["uuid"], folderID: row["folder_id"], folderUUID: row["folder_uuid"]),
                 committed: row["committed"] as Bool)
            }
        }
        guard !pending.isEmpty else { return [] }
        try await StoreFiles.perform {
            for (snapshot, committed) in pending
            where StoreLayout.isOurUUID(snapshot.uuid) && StoreLayout.isOurUUID(snapshot.folderUUID) {
                try StoreFiles.removeTreeBlocking(StoreLayout.partialRelative(snapshot), in: layout)
                // A recorded snapshot's directory is never removed, whatever the table says.
                if !committed { try StoreFiles.removeTreeBlocking(StoreLayout.snapshotRelative(snapshot), in: layout) }
            }
        }
        try await pool.write { db in
            for (snapshot, _) in pending {
                try db.execute(sql: "DELETE FROM pending_snapshots WHERE uuid = ?", arguments: [snapshot.uuid])
            }
        }
        return pending.map(\.0.uuid)
    }

    /// Deletes the copies listed in `pending_deletions` (cleanup's second step), then their rows.
    /// A copy that an entry refers to again is kept, and so is a non-empty directory. Called by the
    /// startup check and by the cleanup job after `prune`.
    public func completePendingDeletions(_ layout: StoreLayout, limit: Int? = nil) async throws -> (deleted: Int, kept: [String]) {
        let (rows, keep) = try await pool.read { db -> ([(path: String, referenced: Bool)], Set<String>) in
            // Deepest first across batches too, so a directory copy is reached after what is in it.
            let rows = try Row.fetchAll(db, sql: """
                SELECT stored_path, EXISTS (SELECT 1 FROM entries e WHERE e.stored_path = p.stored_path) AS referenced
                FROM pending_deletions p
                ORDER BY length(stored_path) - length(replace(stored_path, '/', '')) DESC, stored_path
                LIMIT ?
                """, arguments: [limit ?? -1]).map { (path: $0["stored_path"] as String, referenced: $0["referenced"] as Bool) }
            // Directories above the copies that are themselves copies an entry refers to (a folder's
            // entry and its files' entries live in one snapshot directory): never removed as "empty".
            var ancestors = Set<String>()
            for row in rows {
                let components = row.path.split(separator: "/")
                for end in stride(from: components.count - 1, through: 3, by: -1) {
                    ancestors.insert(components[0..<end].joined(separator: "/"))
                }
            }
            let referenced = try db.cachedStatement(sql: HistoryQuery.storedPathReferenced("").sql)
            let keep = try Set(ancestors.filter { try Bool.fetchOne(referenced, arguments: [$0]) == true })
            return (rows, keep)
        }
        guard !rows.isEmpty else { return (0, []) }
        // Deepest first, so a queued directory copy is emptied before it is removed.
        let ordered = rows.sorted {
            let (a, b) = ($0.path.split(separator: "/").count, $1.path.split(separator: "/").count)
            return a != b ? a > b : $0.path < $1.path
        }
        let (deleted, kept) = try await StoreFiles.perform { () throws -> (Int, [String]) in
            var deleted = 0
            var kept: [String] = []
            for row in ordered {
                guard !row.referenced, (try? PathKey.components(of: row.path)) != nil else {
                    kept.append(row.path)
                    continue
                }
                switch try StoreFiles.removeCopyBlocking(row.path, in: layout, keep: keep) {
                case .removed:
                    deleted += 1
                    DurableSteps.passed("delete")
                case .alreadyGone: break
                case .keptNonEmptyDirectory: kept.append(row.path)
                }
            }
            return (deleted, kept.sorted())
        }
        try await finishDeletions(rows.map(\.path))
        return (deleted, kept)
    }

    private struct StoreScan: Sendable {
        var missing: [String] = []
        var unrecognised: [UnrecognisedItem] = []
    }

    /// Compares the store's top two levels (folder and snapshot directories) with the history.
    private func scanStore(_ layout: StoreLayout) async throws -> StoreScan {
        let known = try await pool.read { db -> (folders: Set<String>, snapshots: Set<String>, referenced: Set<String>) in
            let folders = try String.fetchSet(db, sql: "SELECT uuid FROM folders")
            let snapshots = try String.fetchSet(db, sql: """
                SELECT f.uuid || '/' || s.uuid FROM snapshots s JOIN folders f ON f.id = s.folder_id
                """)
            // The snapshot directory of every copy an entry refers to (the first two components of
            // its stored path); renamed entries refer to copies in older snapshots' directories.
            var referenced = Set<String>()
            let cursor = try String.fetchCursor(db, sql: """
                SELECT DISTINCT stored_path FROM entries WHERE stored_path IS NOT NULL
                """)
            while let path = try cursor.next() {
                referenced.insert(path.split(separator: "/", maxSplits: 2).prefix(2).joined(separator: "/"))
            }
            return (folders, snapshots, referenced)
        }
        return try await StoreFiles.perform {
            var scan = StoreScan()
            for directory in known.referenced.sorted() where try !StoreFiles.existsBlocking(layout.path(of: directory)) {
                scan.missing.append(directory)
            }
            let knownTop = known.folders.union(known.referenced.map { String($0.split(separator: "/")[0]) })
            let knownSecond = known.snapshots.union(known.referenced)
            func unrecognised(_ path: String) throws {
                scan.unrecognised.append(UnrecognisedItem(
                    path: path, allocatedBytes: try StoreFiles.allocatedBytesBlocking(layout.path(of: path))))
            }
            for top in try StoreFiles.namesBlocking(in: layout.root)?.sorted() ?? [] {
                guard knownTop.contains(top) else { try unrecognised(top); continue }
                guard try StoreFiles.isDirectoryBlocking(layout.path(of: top)) else { continue }
                for child in try StoreFiles.namesBlocking(in: layout.path(of: top))?.sorted() ?? []
                where !knownSecond.contains(top + "/" + child) {
                    try unrecognised(top + "/" + child)
                }
            }
            return scan
        }
    }

    /// Checks every copy an entry refers to (and that is not already flagged): it must exist, be of
    /// the entry's kind, and for a file have its size. Missing or damaged copies get their entries
    /// flagged `missing_copy`, so a restore reports them instead of bringing back wrong contents.
    /// Store folders that cannot be opened (a copy of an unreadable folder) leave their copies
    /// unchecked, never flagged. Measured: about 0.1 s for 100,000 copies, so the daily cleanup
    /// checks them all.
    public func checkCopies(_ layout: StoreLayout) async throws -> CopyCheck {
        let copies = try await pool.read { db in
            try Row.fetchAll(db, sql: """
                SELECT stored_path, kind, max(size) AS size FROM entries
                WHERE stored_path IS NOT NULL AND issue IS NOT 'missing_copy'
                GROUP BY stored_path ORDER BY stored_path
                """).map { row in
                CopyCheck.Copy(storedPath: row["stored_path"], kind: EntryKind(rawValue: row["kind"]) ?? .file,
                               size: row["size"])
            }
        }
        var check = try await StoreFiles.perform { try CopyCheck.runBlocking(copies, root: layout.root) }
        guard !check.missing.isEmpty || !check.damaged.isEmpty else { return check }
        let flagged = check.missing + check.damaged
        check.marked = try await pool.write { db in
            let update = try db.cachedStatement(sql: """
                UPDATE entries SET issue = 'missing_copy' WHERE stored_path = ? AND issue IS NOT 'missing_copy'
                """)
            var marked = 0
            for path in flagged {
                try update.execute(arguments: [path])
                marked += db.changesCount
            }
            return marked
        }
        return check
    }

    /// Flags the entries whose copies are in a missing directory, so restore reports the gap
    /// instead of failing on it. The entries stay.
    private func markMissing(_ directories: [String]) async throws -> Int {
        guard !directories.isEmpty else { return 0 }
        return try await pool.write { db in
            var marked = 0
            for directory in directories {
                try db.execute(sql: """
                    UPDATE entries SET issue = 'missing_copy'
                    WHERE (stored_path = ? OR (stored_path >= ? AND stored_path < ?))
                      AND issue IS NOT 'missing_copy'
                    """, arguments: [directory, directory + "/", directory + "0"])
                marked += db.changesCount
            }
            return marked
        }
    }

    /// After a damaged database was replaced, the pending tables describe the store as it was when
    /// the backup was taken: a "pending" snapshot may since have been recorded in the lost database,
    /// and a "pending" copy may since have been shared by a rename. Both are dropped without touching
    /// the store; whatever they named is reported as unrecognised instead.
    func forgetPendingWork() async throws {
        try await pool.write { db in
            try db.execute(sql: "DELETE FROM pending_snapshots; DELETE FROM pending_deletions")
        }
    }
}
