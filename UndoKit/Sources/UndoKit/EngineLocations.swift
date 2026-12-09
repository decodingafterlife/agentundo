import Foundation
import UndoIPC

/// Where the engine keeps its data. Always passed in, never hard-coded, so tests can put everything
/// on a temporary APFS volume (clones only work within one volume).
public struct EngineLocations: Sendable, Equatable {
    /// Root of the clone store: `<root>/store/<folder uuid>/<snapshot uuid>/<relative path>`.
    public let storeRoot: URL
    /// History database (GRDB, WAL mode).
    public let databaseURL: URL
    /// Daily backups of the history database, used to recover from a damaged one.
    public let backupsDirectory: URL
    /// The watched folders, kept outside the database so a damaged database without a usable
    /// backup can be replaced without forgetting which folders are watched.
    public let foldersListURL: URL
    /// Directory holding the missed-checkpoint spool.
    public let spoolDirectory: URL

    /// All locations under one directory, laid out as in production.
    public init(root: URL) {
        storeRoot = root.appendingPathComponent("store", isDirectory: true)
        databaseURL = root.appendingPathComponent("history.sqlite", isDirectory: false)
        backupsDirectory = root.appendingPathComponent("backups", isDirectory: true)
        foldersListURL = root.appendingPathComponent("folders.plist", isDirectory: false)
        spoolDirectory = root
    }

    /// Production locations under `~/Library/Application Support/AgentUndo`. Only the agent uses this.
    /// Computing it creates nothing.
    public static func production() -> EngineLocations? {
        AgentUndoDirectories.applicationSupport.map(EngineLocations.init(root:))
    }
}
