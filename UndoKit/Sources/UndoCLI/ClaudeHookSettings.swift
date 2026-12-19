import Foundation

/// Our hook entries in Claude Code's settings (`hooks.<event>` arrays of matcher groups), added,
/// updated and removed without touching anything else: other groups and handlers are never
/// changed, removed or reordered, and our handlers are never added to someone else's group.
enum ClaudeHookSettings {
    /// Our groups: tool calls that change files, the start of a session, the end of a turn.
    static let events: [(name: String, matcher: String?)] = [
        ("PreToolUse", "Bash|Edit|Write|NotebookEdit"),
        ("SessionStart", nil),
        ("Stop", nil),
    ]
    /// Seconds; past it Claude Code stops waiting (the hook itself never runs past 2.3 s).
    static let timeout = 5

    enum Problem: Error, Equatable, CustomStringConvertible {
        /// The value at `path` is not of the type Claude Code expects there (`expected`).
        case wrongType(path: String, expected: String)

        var description: String {
            switch self {
            case .wrongType(let path, let expected): "\(path) is not \(expected)"
            }
        }
    }

    /// What changed in one event's list.
    enum Change: String, Equatable, Sendable, Encodable {
        case added, updated, unchanged, removed, absent
    }

    /// The installed command: the executable's path in single quotes (a shell command, which every
    /// Claude Code version runs), then the arguments.
    static func command(for executable: String) -> String {
        "'" + executable.replacingOccurrences(of: "'", with: "'\\''") + "' hook claude-code"
    }

    /// The executable path of one of our commands (any copy of agentundo, wherever it was), or nil
    /// if the command is not ours.
    static func executable(inOurCommand command: String) -> String? {
        let suffix = " hook claude-code"
        guard command.hasSuffix(suffix) else { return nil }
        let word = String(command.dropLast(suffix.count))
        var path: String
        if word.hasPrefix("'") {
            // A single-quoted word in which ' is written '\''.
            guard word.hasSuffix("'"), word.count >= 2 else { return nil }
            path = String(word.dropFirst().dropLast())
            let parts = path.components(separatedBy: "'\\''")
            guard !parts.contains(where: { $0.contains("'") }) else { return nil }
            path = parts.joined(separator: "'")
        } else {
            guard !word.contains(where: { $0.isWhitespace || "'\"\\$`;&|<>(){}*?".contains($0) }) else { return nil }
            path = word
        }
        guard path.hasPrefix("/"), path.hasSuffix("/agentundo") else { return nil }
        return path
    }

    static func handler(_ command: String) -> ClaudeJSON {
        .object([.init(key: "type", value: .string("command")), .init(key: "command", value: .string(command)),
                 .init(key: "timeout", value: .number(String(timeout)))])
    }

    static func group(matcher: String?, command: String) -> ClaudeJSON {
        var members: [ClaudeJSON.Member] = []
        if let matcher { members.append(.init(key: "matcher", value: .string(matcher))) }
        members.append(.init(key: "hooks", value: .array([handler(command)])))
        return .object(members)
    }

    private static func isOurs(_ handler: ClaudeJSON) -> Bool {
        guard case .string(let command)? = handler["command"] else { return false }
        return executable(inOurCommand: command) != nil
    }

    /// The executable paths our installed handlers name, in file order (for `doctor`).
    static func installedExecutables(in root: ClaudeJSON) -> [String] {
        executablesByEvent(in: root).flatMap(\.paths)
    }

    /// Per event in the file, in file order, the executable paths our handlers there name.
    static func executablesByEvent(in root: ClaudeJSON) -> [(event: String, paths: [String])] {
        guard let hooks = root["hooks"], case .object(let events) = hooks else { return [] }
        var result: [(event: String, paths: [String])] = []
        for event in events {
            guard case .array(let groups) = event.value else { continue }
            var paths: [String] = []
            for group in groups {
                guard case .array(let handlers)? = group["hooks"] else { continue }
                for handler in handlers {
                    if case .string(let command)? = handler["command"], let path = executable(inOurCommand: command) {
                        paths.append(path)
                    }
                }
            }
            result.append((event.key, paths))
        }
        return result
    }

    /// Checks the types on the way to our entries: the document, `hooks`, each event's list, its
    /// groups and their handler lists. Anything else is never looked at.
    private static func groups(in root: ClaudeJSON, event: String) throws(Problem) -> [ClaudeJSON]? {
        guard case .object = root else { throw .wrongType(path: "the settings file", expected: "a JSON object") }
        guard let hooks = root["hooks"] else { return nil }
        guard case .object = hooks else { throw .wrongType(path: "hooks", expected: "an object") }
        guard let list = hooks[event] else { return nil }
        guard case .array(let groups) = list else { throw .wrongType(path: "hooks.\(event)", expected: "an array") }
        for (index, group) in groups.enumerated() {
            guard case .object = group else { throw .wrongType(path: "hooks.\(event)[\(index)]", expected: "an object") }
            if let handlers = group["hooks"] {
                guard case .array(let items) = handlers else {
                    throw .wrongType(path: "hooks.\(event)[\(index)].hooks", expected: "an array")
                }
                for (item, handler) in items.enumerated() {
                    guard case .object = handler else {
                        throw .wrongType(path: "hooks.\(event)[\(index)].hooks[\(item)]", expected: "an object")
                    }
                }
            }
        }
        return groups
    }

    /// Adds our groups, or points our handlers already there at `command`'s executable (in place,
    /// wherever they are). A group holding only our handlers also gets our matcher and timeout.
    static func install(_ root: ClaudeJSON, command: String) throws(Problem) -> (ClaudeJSON, [String: Change]) {
        var result = root
        var changes: [String: Change] = [:]
        for (event, matcher) in events {
            let existing = try groups(in: result, event: event)
            var groups = existing ?? []
            var found = false
            for index in groups.indices {
                guard case .array(var handlers)? = groups[index]["hooks"] else { continue }
                let ours = handlers.indices.filter { isOurs(handlers[$0]) }
                guard !ours.isEmpty else { continue }
                found = true
                for item in ours {
                    handlers[item].set("command", .string(command))
                    if ours.count == handlers.count { handlers[item].set("timeout", .number(String(timeout))) }
                }
                groups[index].set("hooks", .array(handlers))
                if ours.count == handlers.count {
                    if let matcher { groups[index].set("matcher", .string(matcher)) } else { groups[index].remove("matcher") }
                }
            }
            if !found { groups.append(group(matcher: matcher, command: command)) }
            if groups == existing {
                changes[event] = .unchanged
                continue
            }
            changes[event] = found ? .updated : .added
            var hooks = result["hooks"] ?? .object([])
            hooks.set(event, .array(groups))
            result.set("hooks", hooks)
        }
        return (result, changes)
    }

    /// Removes our handlers from every event, a group they leave empty, an event list that group
    /// leaves empty, and `hooks` if that leaves it empty.
    static func uninstall(_ root: ClaudeJSON) throws(Problem) -> (ClaudeJSON, [String: Change]) {
        guard case .object = root else { throw .wrongType(path: "the settings file", expected: "a JSON object") }
        guard let hooks = root["hooks"] else { return (root, [:]) }
        guard case .object(let events) = hooks else { throw .wrongType(path: "hooks", expected: "an object") }
        var result = root
        var newHooks = hooks
        var changes: [String: Change] = [:]
        for event in events {
            guard let groups = try groups(in: result, event: event.key) else { continue }
            var kept: [ClaudeJSON] = []
            var removed = false
            for group in groups {
                guard case .array(let handlers)? = group["hooks"], handlers.contains(where: isOurs) else {
                    kept.append(group)
                    continue
                }
                removed = true
                let others = handlers.filter { !isOurs($0) }
                if others.isEmpty { continue }
                var trimmed = group
                trimmed.set("hooks", .array(others))
                kept.append(trimmed)
            }
            guard removed else { continue }
            changes[event.key] = .removed
            if kept.isEmpty { newHooks.remove(event.key) } else { newHooks.set(event.key, .array(kept)) }
        }
        guard !changes.isEmpty else { return (root, [:]) }
        if case .object(let left) = newHooks, left.isEmpty { result.remove("hooks") } else { result.set("hooks", newHooks) }
        return (result, changes)
    }

    /// `disableAllHooks: true` in the file: Claude Code runs no hooks at all.
    static func hooksDisabled(_ root: ClaudeJSON) -> Bool {
        root["disableAllHooks"] == .bool(true)
    }
}
