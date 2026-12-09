import Darwin
import Foundation
import GRDB

/// What the agent runs when it starts, before watching anything: open the history, recover it if it
/// is damaged, and check the store against it.
public enum HistoryStartup {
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
    public static func open(locations: EngineLocations, clock: any WallClock) async throws -> Outcome {
        let databaseURL = locations.databaseURL
        var recovery: Recovery?
        let journal: Journal
        do {
            journal = try await Journal.open(at: databaseURL, clock: clock, foldersList: locations.foldersListURL)
        } catch Journal.OpenProblem.damaged(let reason) {
            let replaced = try await Journal.onOpenQueue {
                try replaceDamagedBlocking(databaseURL, reason: reason, backups: locations.backupsDirectory,
                                           now: clock.now())
            }
            journal = try await Journal.open(at: databaseURL, clock: clock, foldersList: locations.foldersListURL)
            try await journal.forgetPendingWork()
            let folders = try await Journal.onOpenQueue { try FolderList.read(from: locations.foldersListURL) }
            var result = replaced
            result.foldersFromList = try await journal.adoptFolders(from: folders)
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
            ]
            switch recovery.source {
            case .backup(let url, let takenAt):
                details["source"] = "backup"
                details["backup"] = url.lastPathComponent
                details["backup_taken_at"] = DatabaseTime.nanoseconds(takenAt)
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
            let candidate = databaseURL.appendingPathExtension("restoring")
            try? FileManager.default.removeItem(at: candidate)
            // Copied (cloned where possible), so the backup itself stays untouched for a later
            // recovery. Unlike store copies, the database may be copied in full.
            guard copyfile(backup.url.path, candidate.path, nil, copyfile_flags_t(COPYFILE_CLONE | COPYFILE_DATA)) == 0 else {
                continue
            }
            do {
                try Journal.preflightBlocking(at: candidate, migrator: HistorySchema.migrator, check: "integrity_check")
            } catch {
                try? FileManager.default.removeItem(at: candidate)
                continue
            }
            guard renamex_np(candidate.path, databaseURL.path, UInt32(RENAME_EXCL)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return Recovery(reason: reason, keptDamagedFiles: kept,
                            source: .backup(backup.url, takenAt: backup.takenAt), foldersFromList: 0)
        }
        return Recovery(reason: reason, keptDamagedFiles: kept, source: .empty, foldersFromList: 0)
    }
}
