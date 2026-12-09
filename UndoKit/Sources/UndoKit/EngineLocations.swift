import Foundation
import UndoIPC

/// Where the engine keeps its data. Always passed in, never hard-coded, so tests can put everything
/// on a temporary APFS volume (clones only work within one volume).
public struct EngineLocations: Sendable, Equatable {
    /// Root of the clone store: `<root>/store/<folder-id>/<snapshot-id>/<relative path>`.
    public let storeRoot: URL
    /// History database (GRDB, WAL mode).
    public let databaseURL: URL
    /// Directory holding the missed-checkpoint spool.
    public let spoolDirectory: URL

    /// All locations under one directory, laid out as in production.
    public init(root: URL) {
        storeRoot = root.appendingPathComponent("store", isDirectory: true)
        databaseURL = root.appendingPathComponent("history.sqlite", isDirectory: false)
        spoolDirectory = root
    }

    /// Production locations under `~/Library/Application Support/AgentUndo`. Only the agent uses this.
    /// Computing it creates nothing.
    public static func production() -> EngineLocations? {
        AgentUndoDirectories.applicationSupport.map(EngineLocations.init(root:))
    }
}
