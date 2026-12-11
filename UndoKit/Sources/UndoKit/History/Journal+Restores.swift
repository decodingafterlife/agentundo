import Foundation
import GRDB

/// Who asked for a restore; shown in the labels of its snapshots.
public enum RestoreInitiator: String, Sendable, Codable, CaseIterable {
    /// `agentundo restore` run in a terminal, where the user answered the prompt.
    case cliTerminal = "cli_terminal"
    /// `agentundo restore` confirmed with `--yes` (needed without a terminal: a script or an agent).
    case cliNoTerminal = "cli"
    /// The menu-bar app, after its confirmation.
    case app

    public var phrase: String {
        switch self {
        case .cliTerminal: "from the CLI in a terminal"
        case .cliNoTerminal: "from the CLI without a terminal"
        case .app: "from the app"
        }
    }
}

/// A restore that started and has not finished (see `pending_restores`).
public struct PendingRestore: Sendable, Equatable {
    public var uuid: String
    public var folderID: FolderID
    public var targetSnapshotID: SnapshotID
    public var targetTime: Date
    /// Set once the current state has been captured: from then on files may have been changed.
    public var beforeSnapshotID: SnapshotID?
    public var initiator: RestoreInitiator
    public var startedAt: Date
    /// Folder-relative directories where the restore's temporary items can be ("" is the folder).
    public var directories: [String]
}

extension PendingRestore: FetchableRecord {
    public init(row: Row) throws {
        uuid = row["uuid"]
        folderID = row["folder_id"]
        targetSnapshotID = row["target_snapshot_id"]
        targetTime = DatabaseTime.date(row["target_time"])
        beforeSnapshotID = row["before_snapshot_id"]
        let initiatorText: String = row["initiator"]
        guard let initiator = RestoreInitiator(rawValue: initiatorText) else {
            throw Journal.Problem.invalidEntry("unknown restore initiator \(initiatorText)")
        }
        self.initiator = initiator
        startedAt = DatabaseTime.date(row["started_at"])
        let text: String = row["directories"]
        directories = try JSONDecoder().decode([String].self, from: Data(text.utf8))
    }
}

extension Journal {
    /// Commits the row of a restore about to start, before anything is captured or changed.
    public func beginRestore(folder: FolderID, target: Snapshot, targetTime: Date, initiator: RestoreInitiator,
                             directories: [String]) async throws -> PendingRestore {
        let restore = PendingRestore(uuid: UUID().uuidString, folderID: folder, targetSnapshotID: target.id,
                                     targetTime: targetTime, beforeSnapshotID: nil, initiator: initiator,
                                     startedAt: clock.now(), directories: directories)
        let list = String(decoding: try JSONEncoder().encode(directories), as: UTF8.self)
        try await withWriter { db in
            try db.execute(sql: """
                INSERT INTO pending_restores (uuid, folder_id, target_snapshot_id, target_time, before_snapshot_id,
                                              initiator, started_at, directories)
                VALUES (?, ?, ?, ?, NULL, ?, ?, ?)
                """, arguments: [restore.uuid, folder, target.id, DatabaseTime.nanoseconds(targetTime),
                                 initiator.rawValue, DatabaseTime.nanoseconds(restore.startedAt), list])
        }
        return restore
    }

    /// Records that the restore's current state is captured: from now on it may change files.
    public func setBeforeSnapshot(_ snapshot: SnapshotID, restore: String) async throws {
        try await withWriter { db in
            try db.execute(sql: "UPDATE pending_restores SET before_snapshot_id = ? WHERE uuid = ?",
                           arguments: [snapshot, restore])
        }
    }

    public func pendingRestores() async throws -> [PendingRestore] {
        try await withReader { try PendingRestore.fetchAll($0, sql: "SELECT * FROM pending_restores ORDER BY started_at") }
    }

    /// Forgets a restore that ended without its restore snapshot (it changed nothing, or it was
    /// interrupted and its temporary items are gone).
    public func removePendingRestore(_ uuid: String) async throws {
        try await withWriter { try $0.execute(sql: "DELETE FROM pending_restores WHERE uuid = ?", arguments: [uuid]) }
    }

    /// The newest time `relativePath` existed at or before `snapshot`, for "it was already deleted
    /// then; it last existed at …". Nil if it never existed before then.
    public func lastExisted(_ relativePath: String, folder: FolderID, before snapshot: SnapshotID) async throws -> Date? {
        try await withReader { db in
            let key = try Self.key(relativePath, folder: folder, db)
            let nanoseconds = try Int64.fetchOne(db, sql: """
                SELECT s.created_at FROM entries e JOIN snapshots s ON s.id = e.snapshot_id
                WHERE e.folder_id = ? AND e.path_key = ? AND e.snapshot_id <= ? AND e.kind <> 'deleted'
                ORDER BY e.snapshot_id DESC LIMIT 1
                """, arguments: [folder, key, snapshot])
            return nanoseconds.map(DatabaseTime.date)
        }
    }
}
