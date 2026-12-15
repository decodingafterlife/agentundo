import Darwin
import Foundation
import GRDB

/// What the agent runs when it starts, before watching anything: open the history, recover it if it
/// is damaged, and check the store against it.
public enum HistoryStartup {
    public enum Reopen: Sendable, Equatable {
        /// The agent is starting.
        case startup
        /// SQLite reported corruption while running (`reported`); `repeated` if a recovery already
        /// happened within the last hour.
        case afterCorruption(String, repeated: Bool)
    }

    public struct Outcome: Sendable {
        public var journal: Journal
        /// Set when the database was damaged and replaced.
        public var recovery: Recovery?
        public var store: StoreReport
    }

    /// Opens the history at `locations`.
    ///
    /// - A database written by a newer AgentUndo, or a file that is not ours, throws
    ///   `Journal.OpenProblem` before anything is written: no migration, no store check, no cleanup.
    /// - A damaged database (corrupt, not a database, or failing `quick_check`) is recovered
    ///   automatically, because pausing until the user acts would leave the next agent run
    ///   unprotected: the damaged file and its WAL files are renamed aside and kept, the newest
    ///   backup that passes `integrity_check` takes its place (or a new database with the folders
    ///   from the folder list), and an alert says so, including the space used by store data the
    ///   recovered history does not know (kept, never deleted). Every copy the recovered history refers
///   to is then checked, and entries whose copy is gone are flagged `missing_copy`.
    /// - Any other error is thrown as is; nothing is renamed or replaced.
    ///
    /// `reopen` is for SQLite reporting corruption while the agent runs (the journal is closed first):
    /// the database is then checked with the full `integrity_check`, and replaced if it fails; if
    /// corruption was already recovered from within the last hour, it is replaced without a check (a
    /// check that passes would not stop the same errors). Replacing never deletes the database: it is
    /// renamed aside like any damaged one.
    public static func open(locations: EngineLocations, clock: any WallClock, reopen: Reopen = .startup) async throws
        -> Outcome
    {
        let databaseURL = locations.databaseURL
        let root = locations.root.path
        try await Journal.onOpenQueue { try DataFolder.prepareBlocking(root) }
        var recovery: Recovery?
        let journal: Journal
        do {
            if case .afterCorruption(let reported, repeated: true) = reopen {
                throw Journal.OpenProblem.damaged("corruption reported again within an hour of a recovery: \(reported)")
            }
            let fullCheck = if case .afterCorruption = reopen { true } else { false }
            journal = try await Journal.open(at: databaseURL, clock: clock, foldersList: locations.foldersListURL,
                                             fullCheck: fullCheck)
        } catch Journal.OpenProblem.damaged(let reason) {
            let replaced = try await Journal.onOpenQueue {
                try replaceDamagedBlocking(databaseURL, reason: reason, backups: locations.backupsDirectory,
                                           now: clock.now())
            }
            journal = try await Journal.open(at: databaseURL, clock: clock, foldersList: locations.foldersListURL)
            try await journal.forgetPendingWork()
            let listed = try await Journal.onOpenQueue { try FolderList.readIfPresent(from: locations.foldersListURL) }
            var result = replaced
            result.foldersFromList = try await journal.adoptFolders(from: listed ?? [])
            // The list is rewritten in the transaction that unwatches a folder: one the backup still
            // watches was unwatched after it, and is unwatched again (its history kept, expiring).
            if let listed {
                let uuids = Set(listed.map(\.uuid))
                for folder in try await journal.folders() where !uuids.contains(folder.uuid) {
                    try await journal.unwatch(folder.id)
                    result.foldersUnwatchedFromList += 1
                }
            }
            recovery = result
        }

        // After a recovery, every copy is checked now, not in the daily batches: the backup's entries
        // can refer to copies deleted after it was taken.
        let store = try await journal.checkStore(StoreLayout(root: locations.storeRoot),
                                                 checkEveryCopy: recovery != nil)
        if let recovery {
            var details: [String: any Sendable] = [
                "reason": recovery.reason,
                "kept_damaged_files": recovery.keptDamagedFiles.map(\.lastPathComponent),
                "unrecognised_items": store.unrecognised.count,
                "unrecognised_bytes": store.unrecognisedBytes,
                "folders_from_list": recovery.foldersFromList,
                "folders_unwatched_from_list": recovery.foldersUnwatchedFromList,
            ]
            switch recovery.source {
            case .backup(let url, let takenAt):
                details["source"] = "backup"
                details["backup"] = url.lastPathComponent
                details["backup_taken_at"] = DatabaseTime.nanoseconds(takenAt)
                details["backup_date"] = takenAt.formatted(Date.ISO8601FormatStyle())
            case .empty:
                details["source"] = "empty"
            }
            try await journal.raiseAlert(.databaseRecovered, details: details)
        }
        return Outcome(journal: journal, recovery: recovery, store: store)
    }

    /// Renames the damaged database and its WAL files aside as `history.damaged-<time>.sqlite[-wal|-shm]`
    /// and puts the newest usable backup in its place, if any. Blocking.
    static func replaceDamagedBlocking(_ databaseURL: URL, reason: String, backups: URL, now: Date) throws -> Recovery {
        let directory = databaseURL.deletingLastPathComponent()
        let stamp = HistoryBackups.fileName(for: now)
            .replacingOccurrences(of: "history-", with: "").replacingOccurrences(of: ".sqlite", with: "")
        var kept: [URL] = []
        for suffix in ["", "-wal", "-shm"] {
            let source = databaseURL.path + suffix
            let target = directory.appendingPathComponent("history.damaged-\(stamp).sqlite\(suffix)")
            if renamex_np(source, target.path, UInt32(RENAME_EXCL)) == 0 {
                kept.append(target)
            } else if errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        for backup in try HistoryBackups.list(in: backups) {
            // Under a temporary name of a new history's form (`NewHistory`): switched to WAL mode
            // there, then put in place whole. A kill leaves a leftover the next open removes.
            let candidate = directory.appendingPathComponent("\(NewHistory.prefix)\(UUID().uuidString).sqlite")
            // Copied (cloned where possible), so the backup itself stays untouched for a later
            // recovery. Unlike store copies, the database may be copied in full.
            guard copyfile(backup.url.path, candidate.path, nil, copyfile_flags_t(COPYFILE_CLONE | COPYFILE_DATA)) == 0 else {
                unlink(candidate.path)
                continue
            }
            do {
                try Journal.preflightBlocking(at: candidate, migrator: HistorySchema.migrator, check: "integrity_check")
            } catch {
                try? FileManager.default.removeItem(at: candidate)
                continue
            }
            do {
                let pool = try Journal.makePool(candidate.path)
                try pool.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }
                try pool.close()
                try NewHistory.installBlocking(candidate, at: databaseURL)
            } catch {
                for suffix in ["", "-wal", "-shm", "-journal"] { unlink(candidate.path + suffix) }
                throw error
            }
            return Recovery(reason: reason, keptDamagedFiles: kept,
                            source: .backup(backup.url, takenAt: backup.takenAt), foldersFromList: 0)
        }
        return Recovery(reason: reason, keptDamagedFiles: kept, source: .empty, foldersFromList: 0)
    }
}
