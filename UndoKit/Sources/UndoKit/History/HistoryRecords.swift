import Foundation
import GRDB
import UndoIPC

public typealias FolderID = Int64
public typealias SnapshotID = Int64
public typealias EntryID = Int64

/// What caused a snapshot.
public enum SnapshotTrigger: String, Sendable, Codable, CaseIterable {
    case baseline, change, checkpoint
    case beforeRestore = "before_restore"
    /// Changes found after the agent was not watching (a restart, dropped events): recorded when
    /// found, without their intermediate versions.
    case rescan
    /// The state a restore left: recorded right after it, labelled with the time restored to and who
    /// started it.
    case restore
}

/// What a path was at a snapshot. A rename is recorded as `deleted` (with `movedTo`) at the old path
/// and a present kind (with `movedFrom`) at the new path, so every entry simply says whether its path
/// existed and what it was.
public enum EntryKind: String, Sendable, Codable, CaseIterable {
    case file, dir, symlink, deleted
}

public enum EntryIssue: String, Sendable, Codable, CaseIterable {
    /// An iCloud dataless file: never read or copied.
    case dataless
    /// The file or folder could not be read (permissions), so it has no copy.
    case unreadable
    case metadataNotPreserved = "metadata_not_preserved"
    /// The entry's copy is missing from the store (found by the startup check).
    case missingCopy = "missing_copy"
}

/// A file time exactly as the file system holds it (`timespec`), so it restores to the nanosecond.
public struct FileTime: Sendable, Equatable, Codable {
    public var seconds: Int64
    public var nanoseconds: Int64

    public init(seconds: Int64, nanoseconds: Int64) {
        self.seconds = seconds
        self.nanoseconds = nanoseconds
    }

    public init(_ time: timespec) {
        self.init(seconds: Int64(time.tv_sec), nanoseconds: Int64(time.tv_nsec))
    }
}

/// Retention follows the license: history nobody can restore is not kept.
public enum LicenseTier: String, Sendable, Codable {
    case free, pro
}

/// How long copies of replaced or deleted versions are kept, per license. The latest version of an
/// existing file is always kept.
public struct RetentionPolicy: Sendable, Equatable {
    public var freeDays: Int
    public var proDays: Int

    public init(freeDays: Int, proDays: Int) {
        self.freeDays = freeDays
        self.proDays = proDays
    }

    /// The product's windows: 7 days free, 30 days Pro. The only place these numbers are set.
    public static let standard = RetentionPolicy(freeDays: 7, proDays: 30)

    public func days(for tier: LicenseTier) -> Int {
        switch tier {
        case .free: freeDays
        case .pro: proDays
        }
    }

    /// The oldest restorable time at `now`.
    public func restorableSince(_ now: Date, tier: LicenseTier) -> Date {
        now.addingTimeInterval(-Double(days(for: tier)) * 86_400)
    }
}

public struct Folder: Sendable, Equatable {
    public var id: FolderID
    public var uuid: String
    /// Absolute path of the folder root, exactly as given.
    public var path: String
    public var caseSensitive: Bool
    /// FSEvents UUID of the folder's volume when its last event ID was saved (nil: none available).
    public var deviceUUID: String?
    /// Inode of the folder itself, to tell it from another folder later put at the same path.
    public var rootInode: UInt64?
    /// The last FSEvents event ID whose changes are recorded; watching resumes after it.
    public var lastEventID: UInt64?
    /// Not watched while paused.
    public var paused: Bool
    public var addedAt: Date
    /// The folder's ignore rules (`IgnoreRules` syntax), seeded from the defaults when it was added.
    public var ignoreRules: String
    /// When the folder stopped being watched; its history expires with the normal retention.
    public var unwatchedAt: Date?
}

public struct Snapshot: Sendable, Equatable {
    public var id: SnapshotID
    public var uuid: String
    public var folderID: FolderID?
    public var createdAt: Date
    public var trigger: SnapshotTrigger
    public var label: String?
    public var sessionID: String?
    public var agent: String?
    /// The prompt (an agent's turn) a checkpoint was asked for in.
    public var promptID: String?
    /// A checkpoint recorded without waiting for every change made just before it (see `v2`).
    public var approximate = false
    /// A checkpoint's paths (each with everything below it) shown at their newest version recorded
    /// before it, not at their state at its marker: they changed after the marker before they could
    /// be copied, or were not recorded in time. Never includes a change made after the marker.
    public var approximatePaths: [String] = []
    /// Why each of `approximatePaths` is approximate (see `v5`). Codes this build does not know
    /// are left out.
    public var approximateReasons: [String: [ApproximateReason]] = [:]
    /// Why the checkpoint is approximate when it lists no paths.
    public var approximateReason: ApproximateReason?
}

/// A checkpoint the hook could not deliver, recorded later from its spool as a label on the newest
/// snapshot at or before the time it was asked for. Approximate: changes made between that snapshot
/// and the request (not yet settled) are not in it.
public struct CheckpointLabel: Sendable, Equatable {
    public var id: Int64
    public var snapshotID: SnapshotID
    public var label: String
    public var sessionID: String?
    public var requestedAt: Date
    public var approximate: Bool
    /// The time asked for was inside this gap: what it restores is the state before the gap.
    public var gapID: Int64?
}

extension CheckpointLabel: FetchableRecord {
    public init(row: Row) throws {
        id = row["id"]
        snapshotID = row["snapshot_id"]
        label = row["label"]
        sessionID = row["session_id"]
        requestedAt = DatabaseTime.date(row["requested_at"])
        approximate = row["approximate"]
        gapID = row["gap_id"]
    }
}

/// One path in a new snapshot, as the snapshot store recorded it.
public struct EntryDraft: Sendable, Equatable {
    public var relativePath: String
    public var kind: EntryKind
    public var movedFrom: String?
    public var movedTo: String?
    public var inode: UInt64?
    public var size: Int64?
    public var mode: UInt16?
    public var bsdFlags: UInt32?
    public var mtime: FileTime?
    public var btime: FileTime?
    /// For change detection only; not restorable.
    public var ctime: FileTime?
    public var linkTarget: Data?
    /// Copy in the store, relative to the store root. Several entries may share one copy (a renamed
    /// folder reuses its clones); cleanup deletes a copy only when no entry refers to it any more.
    public var storedPath: String?
    public var issue: EntryIssue?

    public init(relativePath: String, kind: EntryKind, movedFrom: String? = nil, movedTo: String? = nil,
                inode: UInt64? = nil, size: Int64? = nil, mode: UInt16? = nil, bsdFlags: UInt32? = nil,
                mtime: FileTime? = nil, btime: FileTime? = nil, ctime: FileTime? = nil,
                linkTarget: Data? = nil, storedPath: String? = nil, issue: EntryIssue? = nil) {
        self.relativePath = relativePath
        self.kind = kind
        self.movedFrom = movedFrom
        self.movedTo = movedTo
        self.inode = inode
        self.size = size
        self.mode = mode
        self.bsdFlags = bsdFlags
        self.mtime = mtime
        self.btime = btime
        self.ctime = ctime
        self.linkTarget = linkTarget
        self.storedPath = storedPath
        self.issue = issue
    }
}

/// A new snapshot: everything that changed in a folder since the previous one.
public struct SnapshotDraft: Sendable, Equatable {
    public var uuid: String
    public var folderID: FolderID?
    public var trigger: SnapshotTrigger
    public var label: String?
    public var sessionID: String?
    public var agent: String?
    /// See `Snapshot.promptID`.
    public var promptID: String?
    public var entries: [EntryDraft]
    /// The FSEvents event ID these changes bring the folder up to: saved with the snapshot, in the
    /// same transaction, so watching resumes after it.
    public var lastEventID: UInt64?
    /// The pending restore this snapshot completes: its row is deleted in the same transaction.
    public var finishesRestore: String?
    /// See `Snapshot.approximate`.
    public var approximate: Bool
    /// See `Snapshot.approximatePaths`.
    public var approximatePaths: [String]
    /// See `Snapshot.approximateReasons` and `Snapshot.approximateReason`.
    public var approximateReasons: [String: [ApproximateReason]] = [:]
    public var approximateReason: ApproximateReason?
    public init(uuid: String = UUID().uuidString, folderID: FolderID?, trigger: SnapshotTrigger,
                label: String? = nil, sessionID: String? = nil, agent: String? = nil, entries: [EntryDraft],
                lastEventID: UInt64? = nil, finishesRestore: String? = nil, approximate: Bool = false,
                approximatePaths: [String] = []) {
        self.approximate = approximate
        self.approximatePaths = approximatePaths
        self.lastEventID = lastEventID
        self.finishesRestore = finishesRestore
        self.uuid = uuid
        self.folderID = folderID
        self.trigger = trigger
        self.label = label
        self.sessionID = sessionID
        self.agent = agent
        self.entries = entries
    }
}

/// A recorded entry.
public struct Entry: Sendable, Equatable {
    public var id: EntryID
    public var snapshotID: SnapshotID
    public var folderID: FolderID
    public var relativePath: String
    public var pathKey: String
    public var kind: EntryKind
    public var movedFrom: String?
    public var movedTo: String?
    public var inode: UInt64?
    public var size: Int64?
    public var mode: UInt16?
    public var bsdFlags: UInt32?
    public var mtime: FileTime?
    public var btime: FileTime?
    public var ctime: FileTime?
    public var linkTarget: Data?
    public var storedPath: String?
    public var issue: EntryIssue?
    /// When the path next changed; nil while this is the path's current entry.
    public var supersededAt: Date?
}

/// What a cleanup pass removed from the history, and which store copies may now be deleted.
public struct PruneResult: Sendable, Equatable {
    public var cutoff: Date
    public var removedEntries: Int
    public var removedSnapshots: Int
    /// Store-relative paths no entry refers to any more. Recorded in `pending_deletions` in the same
    /// transaction; the caller deletes the files, then calls `Journal.finishDeletions`.
    public var deletableStoredPaths: [String]
    /// Unwatched folders (uuids) whose history had all expired and that were forgotten. Their store
    /// directories are removed once empty.
    public var forgottenFolders: [String] = []
}

// MARK: - Database mapping

/// Times in the database are integer nanoseconds since 1970 (exact, ordered, valid until 2262).
enum DatabaseTime {
    static func nanoseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000_000_000).rounded())
    }

    static func date(_ nanoseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(nanoseconds) / 1_000_000_000)
    }
}

extension Folder: FetchableRecord {
    public init(row: Row) throws {
        id = row["id"]
        uuid = row["uuid"]
        path = row["path"]
        caseSensitive = row["case_sensitive"]
        deviceUUID = row["device_uuid"]
        rootInode = (row["root_inode"] as Int64?).map { UInt64(bitPattern: $0) }
        lastEventID = (row["last_event_id"] as Int64?).map { UInt64(bitPattern: $0) }
        paused = row["paused"]
        addedAt = DatabaseTime.date(row["added_at"])
        ignoreRules = row["ignore_rules"]
        unwatchedAt = (row["unwatched_at"] as Int64?).map(DatabaseTime.date)
    }
}

private struct BadValue: Error, CustomStringConvertible {
    var column: String
    var value: String
    var description: String { "unexpected \(column) value in history database: \(value)" }
}

private func decode<T: RawRepresentable<String>>(_ row: Row, _ column: String) throws -> T {
    let raw: String = row[column]
    guard let value = T(rawValue: raw) else { throw BadValue(column: column, value: raw) }
    return value
}

extension Snapshot: FetchableRecord {
    public init(row: Row) throws {
        id = row["id"]
        uuid = row["uuid"]
        folderID = row["folder_id"]
        createdAt = DatabaseTime.date(row["created_at"])
        trigger = try decode(row, "trigger")
        label = row["label"]
        sessionID = row["session_id"]
        agent = row["agent"]
        promptID = row["prompt_id"]
        approximate = row["approximate"]
        if let json: String = row["approximate_paths"] {
            approximatePaths = try JSONDecoder().decode([String].self, from: Data(json.utf8))
        }
        if let json: String = row["approximate_reasons"] {
            let codes = try JSONDecoder().decode([String: [String]].self, from: Data(json.utf8))
            approximateReasons = codes.mapValues { $0.compactMap(ApproximateReason.init(rawValue:)) }
        }
        approximateReason = (row["approximate_reason"] as String?).flatMap(ApproximateReason.init(rawValue:))
    }
}

extension Entry: FetchableRecord {
    public init(row: Row) throws {
        id = row["id"]
        snapshotID = row["snapshot_id"]
        folderID = row["folder_id"]
        relativePath = row["rel_path"]
        pathKey = row["path_key"]
        kind = try decode(row, "kind")
        movedFrom = row["moved_from"]
        movedTo = row["moved_to"]
        inode = (row["inode"] as Int64?).map { UInt64(bitPattern: $0) }
        size = row["size"]
        mode = (row["mode"] as Int64?).map { UInt16(truncatingIfNeeded: $0) }
        bsdFlags = (row["bsd_flags"] as Int64?).map { UInt32(truncatingIfNeeded: $0) }
        mtime = Self.fileTime(row, "mtime")
        btime = Self.fileTime(row, "btime")
        ctime = Self.fileTime(row, "ctime")
        linkTarget = row["link_target"]
        storedPath = row["stored_path"]
        let issueRaw: String? = row["issue"]
        issue = try issueRaw.map { raw in
            guard let issue = EntryIssue(rawValue: raw) else { throw BadValue(column: "issue", value: raw) }
            return issue
        }
        supersededAt = (row["superseded_at"] as Int64?).map(DatabaseTime.date)
    }

    private static func fileTime(_ row: Row, _ name: String) -> FileTime? {
        guard let seconds: Int64 = row["\(name)_sec"], let nanoseconds: Int64 = row["\(name)_nsec"] else {
            return nil
        }
        return FileTime(seconds: seconds, nanoseconds: nanoseconds)
    }
}

/// A snapshot being written to the store: recorded in `pending_snapshots` before any copy is made,
/// so the startup check knows its `.partial` (or uncommitted final) directory is ours to remove.
public struct PendingSnapshot: Sendable, Equatable {
    public var uuid: String
    public var folderID: FolderID
    public var folderUUID: String
}

public enum AlertKind: String, Sendable, Equatable, CaseIterable {
    /// Files or folders in the store that the history does not know. Never deleted automatically.
    case unrecognisedStoreData = "unrecognised_store_data"
    /// Snapshot directories the history refers to but the store no longer has.
    case missingCopies = "missing_copies"
    /// The history database was damaged and replaced (from a backup, or empty).
    case databaseRecovered = "database_recovered"
    /// A watched folder is gone from its path (deleted or moved away). Its history is kept.
    case folderMissing = "folder_missing"
    /// A different folder now sits at a watched folder's path. It is not watched in its place.
    case folderReplaced = "folder_replaced"
    /// A restore stopped part way (the agent stopped): some paths were restored, others not. Its
    /// "before restore" snapshot undoes it.
    case restoreInterrupted = "restore_interrupted"
    /// A restore finished, but some paths were skipped or failed.
    case restoreIncomplete = "restore_incomplete"
    /// The store's volume has under 2 GB free (raised whenever it is seen, even if cleanup frees
    /// nothing).
    case diskLow = "disk_low"
    /// macOS refused to let AgentUndo read a watched folder (privacy settings, or its permissions).
    case folderAccessDenied = "folder_access_denied"
    /// The hook could not reach the agent: checkpoints were recorded later from the spool.
    case missedCheckpoints = "missed_checkpoints"
    /// Changes in a watched folder could not be copied (`reason`: `disk_full`, the store's volume is
    /// full). They are kept and retried until a capture succeeds; `folder` names the folder.
    case captureFailed = "capture_failed"
}

public struct Alert: Sendable, Equatable {
    public var id: Int64
    public var kind: String
    public var createdAt: Date
    /// JSON object with the details shown to the user.
    public var detail: String?
    public var dismissedAt: Date?

    /// `detail` decoded, or empty if it is not a JSON object.
    public var details: [String: Any] {
        guard let data = detail?.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }
}

extension Alert: FetchableRecord {
    public init(row: Row) throws {
        id = row["id"]
        kind = row["kind"]
        createdAt = DatabaseTime.date(row["created_at"])
        detail = row["detail"]
        dismissedAt = (row["dismissed_at"] as Int64?).map(DatabaseTime.date)
    }
}

/// Something in the store the history does not know: kept, and reported with the space it uses.
public struct UnrecognisedItem: Sendable, Equatable {
    /// Relative to the store root.
    public var path: String
    public var allocatedBytes: Int64
}

/// What the startup check found and did.
public struct StoreReport: Sendable, Equatable {
    /// Interrupted snapshots whose leftovers (`.partial` or uncommitted directories) were removed.
    public var removedIncompleteSnapshots: [String] = []
    /// Copies deleted for `pending_deletions` rows left by an interrupted cleanup.
    public var deletedCopies: Int = 0
    /// `pending_deletions` rows whose copy an entry still refers to: the copy was kept.
    public var keptReferencedCopies: [String] = []
    /// Snapshot directories (store-relative) that entries refer to but that are missing.
    public var missingDirectories: [String] = []
    /// Individual copies (stored paths) found missing or damaged by the per-copy check, which runs
    /// right after a recovery (and in every daily cleanup).
    public var missingCopies: [String] = []
    /// Entries newly flagged `missing_copy`, for missing directories and missing copies.
    public var entriesMarkedMissing: Int = 0
    public var unrecognised: [UnrecognisedItem] = []

    public var unrecognisedBytes: Int64 { unrecognised.reduce(0) { $0 + $1.allocatedBytes } }
}

/// How a damaged history database was replaced.
public struct Recovery: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        /// A daily backup, taken at `takenAt`.
        case backup(URL, takenAt: Date)
        /// No usable backup: a new database with the watched folders from the folder list.
        case empty
    }

    /// Why the database was considered damaged.
    public var reason: String
    /// The damaged database and its WAL files, renamed aside and kept.
    public var keptDamagedFiles: [URL]
    public var source: Source
    /// Watched folders restored from the folder list (added after the backup, or all of them).
    public var foldersFromList: Int
    /// Folders the backup still watched but the folder list no longer has (unwatched after it).
    public var foldersUnwatchedFromList = 0
}

/// A time the agent was not running: from its last sign of life to its next start.
public struct Gap: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// Stopped cleanly (logout, update, `launchctl` stop).
        case stopped
        /// Killed or crashed: the gap starts at the last heartbeat, up to a minute before it ended.
        case crashed
        /// The history was damaged and replaced by a backup: from the backup's last sign of life to
        /// the recovery, what was recorded is lost.
        case recovered
        /// One folder was not watched (`folderID`): from its unwatch to watching it again.
        case unwatched
    }

    public var id: Int64
    public var startedAt: Date
    public var endedAt: Date
    public var kind: Kind
    /// Set for `unwatched` gaps, which concern one folder; the others concern every folder.
    public var folderID: FolderID?
}

extension Gap: FetchableRecord {
    public init(row: Row) throws {
        id = row["id"]
        startedAt = DatabaseTime.date(row["started_at"])
        endedAt = DatabaseTime.date(row["ended_at"])
        kind = try decode(row, "kind")
        folderID = row["folder_id"]
    }
}
