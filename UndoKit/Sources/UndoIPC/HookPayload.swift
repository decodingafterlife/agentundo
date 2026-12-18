import Foundation

/// The Claude Code hook events `agentundo hook claude-code` is installed for.
public enum HookEvent: String, Codable, Sendable, CaseIterable {
    /// Before a tool runs (matcher `Bash|Edit|Write|NotebookEdit`): a "before" checkpoint.
    case preToolUse = "PreToolUse"
    /// A session starts, resumes, is cleared, compacted or forked: "session started".
    case sessionStart = "SessionStart"
    /// Claude finished responding: an "after" point for the turn.
    case stop = "Stop"
}

/// What the hook takes from Claude Code's JSON on stdin. Only these fields are read; every other
/// field, present or future, is ignored, and a field of an unexpected type counts as missing. The
/// format has changed several times: each known shape has a test fixture.
public struct HookPayload: Equatable, Sendable {
    public var event: HookEvent
    public var sessionID: String
    /// One per user prompt (newer Claude Code): ties a turn's "before" points to its "after".
    public var promptID: String?
    public var cwd: String?
    public var transcriptPath: String?
    /// PreToolUse only.
    public var toolName: String?
    /// Bash's `command`.
    public var command: String?
    /// Edit's and Write's `file_path`, NotebookEdit's `notebook_path` (or `file_path`): absolute.
    public var filePath: String?
    /// Set when a subagent made the call.
    public var agentType: String?
    /// SessionStart: startup, resume, clear, compact or fork.
    public var source: String?

    public init(event: HookEvent, sessionID: String, promptID: String? = nil, cwd: String? = nil,
                transcriptPath: String? = nil, toolName: String? = nil, command: String? = nil,
                filePath: String? = nil, agentType: String? = nil, source: String? = nil) {
        self.event = event
        self.sessionID = sessionID
        self.promptID = promptID
        self.cwd = cwd
        self.transcriptPath = transcriptPath
        self.toolName = toolName
        self.command = command
        self.filePath = filePath
        self.agentType = agentType
        self.source = source
    }

    public enum Problem: Error, Equatable, CustomStringConvertible {
        case notJSONObject
        case missing(String)
        case unknownEvent(String)

        public var description: String {
            switch self {
            case .notJSONObject: "the hook input is not a JSON object"
            case .missing(let field): "the hook input has no \(field)"
            case .unknownEvent(let name): "the hook input is for an event this hook is not for: \(name)"
            }
        }
    }

    /// Longest input read: a Write of a large file carries its whole content.
    public static let maxInputBytes = 64 * 1024 * 1024

    public static func parse(_ data: Data) throws(Problem) -> HookPayload {
        let object: Any
        do { object = try JSONSerialization.jsonObject(with: data) } catch { throw .notJSONObject }
        guard let json = object as? [String: Any] else { throw .notJSONObject }
        func text(_ dictionary: [String: Any], _ key: String) -> String? {
            guard let value = dictionary[key] as? String, !value.isEmpty else { return nil }
            return value
        }
        let input = json["tool_input"] as? [String: Any] ?? [:]
        let event: HookEvent
        if let name = text(json, "hook_event_name") {
            guard let known = HookEvent(rawValue: name) else { throw .unknownEvent(name) }
            event = known
        } else if text(json, "tool_name") != nil {
            event = .preToolUse  // the earliest payloads had no event name
        } else {
            throw .missing("hook_event_name")
        }
        guard let sessionID = text(json, "session_id") else { throw .missing("session_id") }
        return HookPayload(
            event: event, sessionID: sessionID, promptID: text(json, "prompt_id"), cwd: text(json, "cwd"),
            transcriptPath: text(json, "transcript_path"), toolName: text(json, "tool_name"),
            command: text(input, "command"),
            filePath: text(input, "file_path") ?? text(input, "notebook_path"),
            agentType: text(json, "agent_type"), source: text(json, "source"))
    }

    /// The request sent to the agent.
    public func request(time: Date) -> HookRequest {
        HookRequest(event: event, sessionID: sessionID, promptID: promptID, cwd: cwd, transcriptPath: transcriptPath,
                    toolName: toolName, command: command, filePath: filePath, agentType: agentType, source: source,
                    time: time)
    }
}

/// A hook event sent to the agent (`AgentCall.hook`), which picks the watched folders, records a
/// checkpoint in each and answers with them.
public struct HookRequest: Codable, Sendable, Equatable {
    public var event: HookEvent
    public var sessionID: String
    public var promptID: String?
    public var cwd: String?
    public var transcriptPath: String?
    public var toolName: String?
    public var command: String?
    public var filePath: String?
    public var agentType: String?
    public var source: String?
    /// When the hook ran (the spool records it if the agent does not answer).
    public var time: Date

    public init(event: HookEvent, sessionID: String, promptID: String? = nil, cwd: String? = nil,
                transcriptPath: String? = nil, toolName: String? = nil, command: String? = nil,
                filePath: String? = nil, agentType: String? = nil, source: String? = nil, time: Date) {
        self.event = event
        self.sessionID = sessionID
        self.promptID = promptID
        self.cwd = cwd
        self.transcriptPath = transcriptPath
        self.toolName = toolName
        self.command = command
        self.filePath = filePath
        self.agentType = agentType
        self.source = source
        self.time = time
    }

    /// Longest command text kept in a label, in characters.
    public static let commandLabelLength = 200

    /// The checkpoint's label. `relativePath` is the edited file's path inside the folder the
    /// checkpoint is in; without it the absolute path is used (the spool, which has no folder).
    public func label(relativePath: String? = nil) -> String {
        switch event {
        case .sessionStart:
            return "session started" + (source.map { " (\($0))" } ?? "")
        case .stop:
            return "after turn"
        case .preToolUse:
            let tool = toolName ?? "tool"
            if tool == "Bash", let command {
                return "before: " + Self.shortened(command)
            }
            if let path = relativePath ?? filePath {
                return "before: \(tool) \(path.isEmpty ? "." : path)"
            }
            return "before: \(tool)"
        }
    }

    /// Most of a command's first line looked at for secrets before it is shortened (in characters):
    /// the label shows far less, and the rest is never shown.
    static let redactedLength = 8_192

    /// Most of a command looked at to make its label (in characters): the work stays bounded
    /// whatever its size (the hook reads up to 64 MB), so a huge one-line command cannot use up the
    /// hook's budget. A first line that goes past it is cut like any line past `redactedLength`.
    static let labelWindow = 65_536

    /// The command's first non-empty line with likely secrets masked (`LabelRedaction`), its runs
    /// of whitespace made single spaces, cut at a character boundary with "…" if longer than
    /// `commandLabelLength` characters or if more lines follow. Masking comes before the cut, so a
    /// secret is never cut short and shown in part. Only the first `labelWindow` characters are read.
    static func shortened(_ command: String) -> String {
        let window = command.prefix(labelWindow)
        let truncated = window.endIndex < command.endIndex
        let lines = window.split(whereSeparator: \.isNewline)
        guard let index = lines.firstIndex(where: { !$0.allSatisfy(\.isWhitespace) }) else {
            return truncated ? "…" : "(empty command)"
        }
        let line = lines[index]
        // The line ends inside the window when a newline follows it there, or the window is all.
        let complete = line.endIndex < window.endIndex || !truncated
        let more = lines[(index + 1)...].contains { !$0.allSatisfy(\.isWhitespace) } || (truncated && complete)
        let head = line.prefix(redactedLength)
        let first = LabelRedaction.redact(String(head)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if first.count > commandLabelLength || head.endIndex < line.endIndex || !complete {
            return String(first.prefix(commandLabelLength)) + "…"
        }
        return more ? first + " …" : first
    }
}
