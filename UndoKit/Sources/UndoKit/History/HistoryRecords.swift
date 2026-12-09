import Foundation
import GRDB

public typealias FolderID = Int64
public typealias SnapshotID = Int64
public typealias EntryID = Int64

/// What caused a snapshot.
public enum SnapshotTrigger: String, Sendable, Codable, CaseIterable {
    case baseline, change, checkpoint
    case beforeRestore = "before_restore"
    case missedCheckpoint = "missed_checkpoint"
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
    public var deviceUUID: String?
    public var addedAt: Date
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
    public var entries: [EntryDraft]

    public init(uuid: String = UUID().uuidString, folderID: FolderID?, trigger: SnapshotTrigger,
                label: String? = nil, sessionID: String? = nil, agent: String? = nil, entries: [EntryDraft]) {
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
        addedAt = DatabaseTime.date(row["added_at"])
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
