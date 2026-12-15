import Darwin
import Foundation

/// The time to restore to: a moment, or a recorded snapshot (a checkpoint, or a "before restore"
/// snapshot to undo a restore).
public enum RestorePoint: Sendable, Equatable {
    case time(Date)
    case snapshot(SnapshotID)
}

/// What to restore: the whole folder, or a set of folder-relative paths, each with everything below
/// it (one path, or every path an agent run changed).
public enum RestoreScope: Sendable, Equatable {
    case folder
    case paths([String])
}

/// One change a restore makes, as shown in the preview.
public struct RestoreAction: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        /// The path did not exist now; it is created as it was.
        case create
        /// The path exists with other contents, kind, name spelling or metadata; it is replaced.
        case replace
        /// The path exists now and did not then; it is deleted (after being saved).
        case delete
        /// A folder that stays: only its metadata (or name spelling) is set back.
        case metadata
    }

    public var kind: Kind
    /// The exact name: as restored for create, replace and metadata; as it is now for delete.
    public var path: String
    /// What differs, for the preview ("contents", "kind: folder → file", "created after the target
    /// time"…).
    public var details: [String]
    /// The item or its folder is locked (`uchg`/`uappnd`): changed only if the user confirmed
    /// unlocking it.
    public var locked: Bool
    /// Removed together with a folder that becomes a file or symlink, not on its own.
    public var removedWithParent: Bool
    /// What the path was at the target time; nil for a delete.
    public var target: Entry?
    /// What is on disk now; nil for a create.
    public var current: RestoreCurrentItem?
}

/// An item on disk now, as the planner found it (`lstat`, never following symlinks).
public struct RestoreCurrentItem: Sendable, Equatable {
    /// Exact relative path, as read from the disk.
    public var path: String
    public var kind: EntryKind
    public var inode: UInt64
    public var size: Int64
    public var mode: UInt16
    public var flags: UInt32
    public var mtime: FileTime
    public var ctime: FileTime
    public var btime: FileTime
    public var owner: uid_t
    /// An iCloud placeholder: its contents cannot be saved without downloading them.
    public var dataless: Bool
    /// A FIFO, socket or device, or another volume's mount point: never changed.
    public var unsupported: Bool
    /// Its ACL denies deleting it: like `uchg`, it is changed only if unlocking was confirmed (the
    /// ACL is then removed after it is saved).
    public var deniesDelete: Bool
    /// A digest of its extended attributes and ACL when the plan compared them with the store copy
    /// (`MetadataChecks`): part of the plan hash, so a change after the preview is refused.
    public var metadata: String?
    /// A folder holding something a restore never touches (ignored items, temporary items, another
    /// volume, AgentUndo's own data, or contents it could not read): it is never deleted.
    public var keepsItems: Bool

    init(path: String, _ info: stat, kind: EntryKind, dataless: Bool = false, unsupported: Bool = false) {
        self.path = path
        self.kind = kind
        inode = UInt64(info.st_ino)
        size = Int64(info.st_size)
        mode = UInt16(info.st_mode)
        flags = info.st_flags
        mtime = FileTime(info.st_mtimespec)
        ctime = FileTime(info.st_ctimespec)
        btime = FileTime(info.st_birthtimespec)
        owner = info.st_uid
        self.dataless = dataless
        self.unsupported = unsupported
        deniesDelete = false
        keepsItems = false
        metadata = nil
    }

    /// Whether the history entry describes this item as it is (same test as a capture's).
    func matches(_ entry: Entry) -> Bool {
        entry.kind == kind && entry.inode == inode && entry.mode == mode && entry.bsdFlags == flags
            && entry.mtime == mtime && entry.ctime == ctime && (kind == .dir || entry.size == size)
    }
}

/// A path the restore leaves as it is, with the reason. Always shown; never skipped silently.
public struct RestoreCannot: Sendable, Equatable {
    public enum Reason: String, Sendable, Equatable {
        case missingCopy = "missing_copy"
        case datalessThen = "dataless_then"
        case unreadableThen = "unreadable_then"
        case noCopy = "no_copy"
        case datalessNow = "dataless_now"
        case unsupportedNow = "unsupported_now"
        case systemLocked = "system_locked"
        case otherOwner = "other_owner"
        case readOnlyFolder = "read_only_folder"
        case notAFolderInPath = "not_a_folder_in_path"
        case keepsItems = "keeps_items"
        case parentNotRestorable = "parent_not_restorable"
        case didNotExist = "did_not_exist"
    }

    public var path: String
    public var reason: Reason

    public var description: String {
        switch reason {
        case .missingCopy: "its copy from then is missing from the store"
        case .datalessThen: "it was an iCloud placeholder then; no copy was made"
        case .unreadableThen: "it could not be read then; no copy was made"
        case .noCopy: "no copy of it from then exists"
        case .datalessNow: "it is an iCloud placeholder now; its current version cannot be saved first"
        case .unsupportedNow: "it is a special file or another volume now; AgentUndo does not change it"
        case .systemLocked: "it or its folder is locked by the system (only an administrator can unlock it)"
        case .otherOwner: "it or its folder belongs to another user"
        case .readOnlyFolder: "its folder is read-only"
        case .notAFolderInPath: "a symlink or file is now where one of its folders should be"
        case .keepsItems: "the folder holds items a restore never touches (ignored or unreadable items)"
        case .parentNotRestorable: "a folder above it cannot be restored"
        case .didNotExist: "it did not exist then, and does not exist now"
        }
    }
}

/// Everything a restore would do, computed without writing anything. Shown as the preview (and as
/// the whole output of `--dry-run`); the restore runs only with its `hash`.
public struct RestorePlan: Sendable, Equatable {
    public var folderID: FolderID
    public var folderPath: String
    public var scope: RestoreScope
    public var point: RestorePoint
    /// The snapshot whose state is restored, and the time asked for (its time for a snapshot point).
    public var targetSnapshot: Snapshot
    public var targetTime: Date
    /// In path-key order.
    public var actions: [RestoreAction]
    public var cannot: [RestoreCannot]
    /// Paths already as they were: nothing to do.
    public var unchanged: Int
    /// Paths left out because the folder's ignore rules match them.
    public var ignored: Int
    /// Set when the target time falls while AgentUndo was not running.
    public var gapNotice: GapNotice?
    public var notes: [String]
    /// Identifies this exact plan; the restore refuses to run if the folder changed since.
    public var hash: String

    public var deletions: Int { actions.count { $0.kind == .delete } }
    public var locked: Int { actions.count(where: \.locked) }

    static let undoNote = "The current versions are saved first, in a \u{201C}before restore\u{201D} snapshot, so this restore can be undone."
    static let editorNote = "Editors that have a restored file open may later save their copy over the restored version: close or reload those files."
}

/// What the user confirmed. The restore runs only if `planHash` matches the plan made again just
/// before it starts.
public struct RestoreConfirmation: Sendable, Equatable {
    public var planHash: String
    /// Required when the plan deletes anything.
    public var allowDeletes: Bool
    /// Also change locked items (clearing `uchg`/`uappnd` on them, putting the recorded flags back).
    public var unlockLocked: Bool
    public var initiator: RestoreInitiator

    public init(planHash: String, allowDeletes: Bool, unlockLocked: Bool, initiator: RestoreInitiator) {
        self.planHash = planHash
        self.allowDeletes = allowDeletes
        self.unlockLocked = unlockLocked
        self.initiator = initiator
    }
}

/// A path a restore did not restore, with why.
public struct RestoreIssue: Sendable, Equatable {
    public var path: String
    public var reason: String
}

/// What a restore did.
public struct RestoreReport: Sendable, Equatable {
    public var targetTime: Date
    /// The state before the restore: restoring to it undoes the restore.
    public var beforeSnapshot: Snapshot
    /// The state the restore left.
    public var restoreSnapshot: Snapshot
    public var restored: [String]
    public var notRestored: [RestoreIssue]
    public var gapNotice: GapNotice?
    /// What to know now that the restore is done (the plan's notes were shown before it).
    public var notes: [String]

    public var isComplete: Bool { notRestored.isEmpty }
}

public enum RestoreProblem: Error, Equatable, CustomStringConvertible {
    /// The folder changed since the preview: review it again.
    case planChanged
    case deletionsNotConfirmed(Int)
    /// The time is before what the license keeps.
    case outsideRetention(restorableSince: Date)
    /// Nothing was recorded for the folder at or before the time.
    case nothingRecorded(Date)
    case snapshotNotInFolder(SnapshotID)
    /// The single path to restore did not exist at the time (it last existed at `lastExisted`, if
    /// ever) and does not exist now.
    case notPresent(path: String, lastExisted: Date?)
    case noPaths
    /// A different folder is at the watched folder's path.
    case folderReplaced(String)

    public var description: String {
        let formatter = ISO8601DateFormatter()
        switch self {
        case .planChanged: return "the folder changed since the preview; review the restore again"
        case .deletionsNotConfirmed(let count): return "the restore deletes \(count) item(s); confirm the deletions to run it"
        case .outsideRetention(let since):
            return "that time is too old: history is kept back to \(formatter.string(from: since))"
        case .nothingRecorded(let date): return "nothing was recorded for this folder at or before \(formatter.string(from: date))"
        case .snapshotNotInFolder(let id): return "snapshot \(id) belongs to another folder"
        case .notPresent(let path, let lastExisted):
            if let lastExisted {
                return "\(path) did not exist at that time; it last existed at \(formatter.string(from: lastExisted))"
            }
            return "\(path) did not exist at that time or before"
        case .noPaths: return "no paths to restore"
        case .folderReplaced(let path): return "a different folder is now at \(path); it is not restored into"
        }
    }
}
