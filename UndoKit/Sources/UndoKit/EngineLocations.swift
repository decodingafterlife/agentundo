import Foundation
import UndoIPC

/// Where the engine keeps its data. Always passed in, never hard-coded, so tests can put everything
/// on a temporary APFS volume (clones only work within one volume).
public struct EngineLocations: Sendable, Equatable {
    /// The engine's data folder, holding everything below. Never watched, never walked into.
    public let root: URL
    /// Root of the clone store: `<root>/store.noindex/<folder uuid>/<snapshot uuid>/<relative path>`.
    /// The `.noindex` extension keeps Spotlight out of it; it is also excluded from Time Machine.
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
    /// Flush markers: `<root>/markers/<folder uuid>/`, one directory per watched folder, watched by
    /// that folder's event stream (see `FSEventsSource`).
    public let markersDirectory: URL

    /// All locations under one directory, laid out as in production.
    public init(root: URL) {
        self.root = root
        storeRoot = root.appendingPathComponent("store.noindex", isDirectory: true)
        databaseURL = root.appendingPathComponent("history.sqlite", isDirectory: false)
        backupsDirectory = root.appendingPathComponent("backups", isDirectory: true)
        foldersListURL = root.appendingPathComponent("folders.plist", isDirectory: false)
        spoolDirectory = root
        markersDirectory = root.appendingPathComponent("markers", isDirectory: true)
    }

    /// Production locations under `~/Library/Application Support/AgentUndo`. Only the agent uses this.
    /// Computing it creates nothing.
    public static func production() -> EngineLocations? {
        AgentUndoDirectories.applicationSupport.map(EngineLocations.init(root:))
    }
}
