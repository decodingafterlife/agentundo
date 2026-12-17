import Darwin
import Foundation
import GRDB
import UndoIPC

/// What one ingest of the missed-checkpoint spool found.
public struct SpoolIngest: Sendable, Equatable {
    /// Missed checkpoints recorded (each as labels on one or more folders' snapshots).
    public var recorded = 0
    /// Labels placed: one per folder the checkpoint concerns.
    public var labels = 0
    /// Checkpoints asked for at a time inside a gap: their labels carry it.
    public var inGap = 0
    /// Checkpoints with no snapshot at or before their time in any folder: nothing to label.
    public var unplaced = 0
    /// Lines for checkpoints the agent did record (it answered after the hook's deadline): dropped.
    public var alreadyRecorded = 0
    /// Lines that were not a valid record: counted and skipped.
    public var malformed = 0
    /// A spool file was at its size limit, so the hook may have dropped later checkpoints.
    public var spoolWasFull = false
}

/// Ingests the hook's missed-checkpoint spool (`MissedCheckpointSpool`).
///
/// No snapshot is taken: by the time the spool is read, the command the checkpoint was for has
/// usually run ("before: rm -rf dist" would capture the folder without dist). Instead the checkpoint
/// labels the newest snapshot at or before the time it was asked for, marked approximate (changes not
/// yet settled then are not in that snapshot), in the watched folder containing the session's `cwd`;
/// without a `cwd` inside a watched folder, in the folders this session's recorded checkpoints are
/// in, or every watched folder if it has none. A time inside a gap links the gap, whose notice the
/// restore shows.
///
/// The spool is renamed to `missed-checkpoints.<uuid>.ingesting` first (atomic: hooks running
/// meanwhile start a new spool), and the file is deleted only after the transaction commits. The
/// transaction also marks the file as ingested, so a stop between the commit and the deletion never
/// records its lines twice; files left over from an earlier start are ingested (or just deleted) first.
extension Journal {
    static let ingestingPrefix = "missed-checkpoints."
    static let ingestingSuffix = ".ingesting"
    /// A recorded checkpoint this long after the hook's time is the one the line describes.
    static let checkpointMatchWindow: Int64 = 60_000_000_000

    public func ingestMissedCheckpoints(from directory: URL) async throws -> SpoolIngest {
        let files = try await StoreFiles.perform { try Self.claimSpoolBlocking(in: directory) }
        var total = SpoolIngest()
        for file in files {
            let name = file.lastPathComponent
            let markKey = "spool.ingested." + name
            let (lines, full) = try await StoreFiles.perform { try Self.readSpoolBlocking(file) }
            let records = lines.compactMap { try? MissedCheckpointSpool.decode($0) }
            let malformed = lines.count - records.count
            // The cwd as given and with symlinks resolved (/tmp is /private/tmp; folders are stored
            // resolved). Only the directory itself is resolved; nothing inside it is opened.
            let resolved: [String?] = try await StoreFiles.perform {
                records.map { record in
                    guard let cwd = record.cwd, cwd.hasPrefix("/"), let real = realpath(cwd, nil) else { return nil }
                    defer { free(real) }
                    return String(cString: real)
                }
            }
            let now = DatabaseTime.nanoseconds(clock.now())
            let window = Self.checkpointMatchWindow
            let result = try await pool.write { db -> SpoolIngest in
                var result = SpoolIngest(malformed: malformed, spoolWasFull: full)
                if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM meta WHERE key = ?)", arguments: [markKey]) == true {
                    return SpoolIngest()  // committed before; only the file was left
                }
                let watchedFolders = try Folder.fetchAll(db, sql: "SELECT * FROM folders WHERE unwatched_at IS NULL ORDER BY id")
                let watched = watchedFolders.map(\.id)
                for (record, resolvedCWD) in zip(records, resolved) {
                    let time = DatabaseTime.nanoseconds(record.time)
                    let recorded = try Bool.fetchOne(db, sql: """
                        SELECT EXISTS (SELECT 1 FROM snapshots WHERE trigger = 'checkpoint' AND session_id = ?
                          AND label IS ? AND created_at BETWEEN ? AND ?)
                        """, arguments: [record.sessionID, record.label, time &- 1_000_000_000, time &+ window]) ?? false
                    if recorded {
                        result.alreadyRecorded += 1  // the agent answered late: it counted the event then
                        continue
                    }
                    try Self.noteSessionEvent(SessionEvent(sessionID: record.sessionID, agent: "claude-code", time: record.time,
                                                           cwd: record.cwd, missed: true), db: db)
                    let sessionFolders = try Int64.fetchAll(db, sql: """
                        SELECT DISTINCT folder_id FROM snapshots WHERE session_id = ? AND folder_id IS NOT NULL ORDER BY folder_id
                        """, arguments: [record.sessionID]).filter(watched.contains)
                    var cwdFolder: Folder?
                    for candidate in [record.cwd, resolvedCWD].compactMap({ $0 }) where cwdFolder == nil {
                        cwdFolder = try Folder.innermost(containing: candidate, in: watchedFolders)
                    }
                    let targets = cwdFolder.map { [$0.id] } ?? (sessionFolders.isEmpty ? watched : sessionFolders)
                    var placed = false
                    var gapped = false
                    for folder in targets {
                        guard let snapshot = try Int64.fetchOne(db, sql: """
                            SELECT id FROM snapshots WHERE folder_id = ? AND created_at <= ?
                            ORDER BY created_at DESC, id DESC LIMIT 1
                            """, arguments: [folder, time]) else { continue }
                        let gap = try Int64.fetchOne(db, sql: """
                            SELECT id FROM gaps WHERE started_at <= ? AND ended_at >= ? AND (folder_id IS NULL OR folder_id = ?)
                            ORDER BY ended_at LIMIT 1
                            """, arguments: [time, time, folder])
                        try db.execute(sql: """
                            INSERT INTO checkpoint_labels (snapshot_id, label, session_id, requested_at, approximate, gap_id)
                            VALUES (?, ?, ?, ?, 1, ?)
                            """, arguments: [snapshot, record.label, record.sessionID, time, gap])
                        result.labels += 1
                        placed = true
                        gapped = gapped || gap != nil
                    }
                    if placed { result.recorded += 1 } else { result.unplaced += 1 }
                    if gapped { result.inGap += 1 }
                }
                try db.execute(sql: "INSERT INTO meta (key, value) VALUES (?, ?)", arguments: [markKey, String(now)])
                return result
            }
            try await StoreFiles.perform {
                if unlink(file.path) != 0 && errno != ENOENT {
                    throw StoreFiles.Problem.system("unlink", path: file.path, errno: errno)
                }
            }
            try await pool.write { try $0.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [markKey]) }
            total.recorded += result.recorded
            total.labels += result.labels
            total.inGap += result.inGap
            total.unplaced += result.unplaced
            total.alreadyRecorded += result.alreadyRecorded
            total.malformed += result.malformed
            total.spoolWasFull = total.spoolWasFull || result.spoolWasFull
        }
        if total.recorded > 0 || total.unplaced > 0 || total.malformed > 0 || total.spoolWasFull {
            try await raiseAlert(.missedCheckpoints, details: [
                "recorded": total.recorded, "in_gap": total.inGap, "unplaced": total.unplaced,
                "malformed": total.malformed, "spool_was_full": total.spoolWasFull,
            ])
        }
        return total
    }

    /// The missed-checkpoint labels on these snapshots.
    public func checkpointLabels(on snapshots: [SnapshotID]) async throws -> [CheckpointLabel] {
        guard !snapshots.isEmpty else { return [] }
        return try await pool.read { db in
            try CheckpointLabel.fetchAll(db, sql: """
                SELECT * FROM checkpoint_labels WHERE snapshot_id IN (\(snapshots.map { _ in "?" }.joined(separator: ",")))
                ORDER BY requested_at, id
                """, arguments: StatementArguments(snapshots))
        }
    }

    /// The gap a label's time was in, for its notice.
    public func gap(id: Int64) async throws -> Gap? {
        try await pool.read { try Gap.fetchOne($0, sql: "SELECT * FROM gaps WHERE id = ?", arguments: [id]) }
    }

    /// Renames the spool for ingesting and returns every file to ingest (leftovers first, by name).
    static func claimSpoolBlocking(in directory: URL) throws -> [URL] {
        let spool = directory.appendingPathComponent(MissedCheckpointSpool.fileName)
        let claimed = directory.appendingPathComponent(ingestingPrefix + UUID().uuidString + ingestingSuffix)
        if renamex_np(spool.path, claimed.path, UInt32(RENAME_EXCL)) != 0, errno != ENOENT {
            throw StoreFiles.Problem.system("rename", path: spool.path, errno: errno)
        }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        return names.filter { $0.hasPrefix(ingestingPrefix) && $0.hasSuffix(ingestingSuffix) }
            .sorted().map { directory.appendingPathComponent($0) }
    }

    /// The lines of a spool file (a regular file, never followed through a symlink), and whether it
    /// had reached the size at which the hook stops appending. Reads at most twice that size.
    static func readSpoolBlocking(_ url: URL) throws -> (lines: [Data], full: Bool) {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw StoreFiles.Problem.system("open", path: url.path, errno: errno) }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw StoreFiles.Problem.system("fstat", path: url.path, errno: errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { return ([], false) }
        let limit = 2 * MissedCheckpointSpool.maxFileBytes
        var data = Data(count: min(Int(info.st_size), limit))
        let count = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        guard count >= 0 else { throw StoreFiles.Problem.system("read", path: url.path, errno: errno) }
        data.removeSubrange(count...)
        let lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true).map { Data($0) }
        return (lines, info.st_size >= MissedCheckpointSpool.maxFileBytes)
    }
}
