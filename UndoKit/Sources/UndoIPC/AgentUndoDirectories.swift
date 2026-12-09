import Foundation

/// Well-known locations shared by the agent and the CLI.
public enum AgentUndoDirectories {
    /// `~/Library/Application Support/AgentUndo`: store, history database and missed-checkpoint spool.
    /// Computed only; never created here.
    public static var applicationSupport: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("AgentUndo", isDirectory: true)
    }
}
