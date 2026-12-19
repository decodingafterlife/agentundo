import Foundation
import UndoIPC

/// Everything the CLI reads from or writes to the outside, so `run` can be tested in-process.
public struct CLIContext: Sendable {
    /// Writes one line (a newline is added) to standard output.
    public var out: @Sendable (String) -> Void
    /// Writes the text exactly as given to standard error (prompts and progress add no newline).
    public var err: @Sendable (String) -> Void
    /// One line from standard input without the newline; nil at end of input.
    public var readLine: @Sendable () async -> String?
    /// Standard input and standard error are terminals: prompts can be shown and answered.
    public var isInteractive: Bool
    /// Standard error is a terminal: progress lines can be redrawn in place.
    public var stderrIsTerminal: Bool
    public var now: @Sendable () -> Date
    public var timeZone: TimeZone
    public var currentDirectory: String
    public var home: String
    public var version: String
    /// This executable's path (to check which `agentundo` is on PATH).
    public var executablePath: String
    public var path: String
    /// Called with a note to print if the user interrupts (Ctrl-C), or nil when there is none.
    public var setInterruptNote: @Sendable (String?) -> Void
    /// The missed-checkpoint spool's folder, where the hook keeps its circuit breaker: `doctor`
    /// reads it itself, since an agent that is not answering cannot report it.
    public var spoolDirectory: URL?
    /// The environment (`CLAUDE_CONFIG_DIR` moves Claude Code's settings).
    public var environment: [String: String] = [:]
    /// The user's setting for `doctor`'s check of Claude Code sessions that sent no hook events
    /// (on unless turned off in the app's preferences).
    public var checkClaudeSessions = true
    /// The command that turns that check off, shown with its warning.
    public var claudeSessionCheckOff = "defaults write <the app's bundle identifier> \(claudeSessionCheckSetting) -bool false"
    /// The preference key of that setting.
    public static let claudeSessionCheckSetting = "CheckClaudeSessionsWithoutHooks"

    public init(out: @escaping @Sendable (String) -> Void, err: @escaping @Sendable (String) -> Void,
                readLine: @escaping @Sendable () async -> String?, isInteractive: Bool, stderrIsTerminal: Bool,
                now: @escaping @Sendable () -> Date = { Date() }, timeZone: TimeZone = .current,
                currentDirectory: String, home: String, version: String, executablePath: String, path: String,
                setInterruptNote: @escaping @Sendable (String?) -> Void = { _ in }, spoolDirectory: URL? = nil) {
        self.spoolDirectory = spoolDirectory
        self.out = out
        self.err = err
        self.readLine = readLine
        self.isInteractive = isInteractive
        self.stderrIsTerminal = stderrIsTerminal
        self.now = now
        self.timeZone = timeZone
        self.currentDirectory = currentDirectory
        self.home = home
        self.version = version
        self.executablePath = executablePath
        self.path = path
        self.setInterruptNote = setInterruptNote
    }
}

/// The CLI's exit codes (also listed by `agentundo help`).
public enum ExitCode: Int32, Sendable, CaseIterable {
    case success = 0
    /// An unexpected failure (the agent's `failed`, I/O).
    case failure = 1
    /// Bad arguments, an unreadable, ambiguous or future time.
    case usage = 2
    /// Not confirmed: answered no at a prompt, or `--yes` missing without a terminal.
    case notConfirmed = 3
    /// Refused: not watched, outside the restore window, privacy denied, overlapping folders,
    /// deleting history (needs the app).
    case refused = 4
    /// A restore that did not restore everything (the undo command is printed).
    case partial = 5
    /// The folder changed since the preview, or the preview expired: run the command again.
    case planChanged = 6
    /// The background agent is not reachable, not ready, or a different version.
    case agentUnavailable = 7
    /// Interrupted (Ctrl-C).
    case interrupted = 130

    var meaning: String {
        switch self {
        case .success: "success (also a dry run, or nothing to restore)"
        case .failure: "unexpected failure"
        case .usage: "bad arguments, or a time that cannot be read, is ambiguous or is in the future"
        case .notConfirmed: "not confirmed: answered no, or --yes missing without a terminal"
        case .refused: "refused: not watched, outside the restore window, privacy denied, overlapping folders, deleting history"
        case .partial: "restore incomplete: some paths were not restored (the undo command is printed)"
        case .planChanged: "the folder changed since the preview, or the preview expired: run the command again"
        case .agentUnavailable: "the background agent is not reachable, not ready, or a different version"
        case .interrupted: "interrupted (Ctrl-C)"
        }
    }
}

/// A failure the CLI reports: its exit code, a short code for `--json`, and the message.
struct CLIError: Error, Equatable {
    var exit: ExitCode
    var code: String
    var message: String

    static func usage(_ message: String) -> CLIError { CLIError(exit: .usage, code: "usage", message: message) }

    init(exit: ExitCode, code: String, message: String) {
        self.exit = exit
        self.code = code
        self.message = message
    }

    init(_ error: AgentCallError) {
        switch error {
        case .unavailable:
            self.init(exit: .agentUnavailable, code: "agent_unreachable",
                      message: "AgentUndo's background agent is not running or not reachable. Open the AgentUndo app (it starts the agent), then try again.")
        case .timedOut:
            self.init(exit: .agentUnavailable, code: "agent_timeout",
                      message: "AgentUndo's background agent did not answer in time.")
        case .badProxy, .badReply:
            self.init(exit: .failure, code: "bad_reply", message: error.description)
        case .agent(let agentError):
            switch agentError {
            case .protocolMismatch:
                self.init(exit: .agentUnavailable, code: "protocol_mismatch", message: agentError.description)
            case .notReady:
                self.init(exit: .agentUnavailable, code: "agent_not_ready", message: agentError.description)
            case .refused(let reason) where reason.hasPrefix("this preview has expired"):
                self.init(exit: .planChanged, code: "preview_expired",
                          message: "The preview expired (previews are kept 10 minutes). Run the command again.")
            case .refused(let reason):
                self.init(exit: .refused, code: "refused", message: reason)
            case .privacyDenied(_, let message):
                self.init(exit: .refused, code: "privacy_denied", message: message)
            case .planChanged:
                self.init(exit: .planChanged, code: "plan_changed",
                          message: "The folder changed after the preview, so nothing was restored. Run the command again to see the new preview.")
            case .notFound(let what):
                self.init(exit: .refused, code: "not_found", message: "Not found: \(what)")
            case .failed(let reason):
                self.init(exit: .failure, code: "failed", message: reason)
            }
        }
    }
}
