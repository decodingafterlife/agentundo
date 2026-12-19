import Darwin
import Foundation
import os
import UndoIPC

/// The `agentundo` command (everything but `hook`, which `main` handles before anything else so
/// it stays fast).
public enum CLI {
    /// Runs one command and returns its exit code. Never calls `exit`.
    public static func run(_ arguments: [String], context: CLIContext, agent: any AgentRequesting) async -> Int32 {
        let json = arguments.contains("--json")
        let session = Session(context: context, agent: agent, json: json)
        do {
            return try await session.dispatch(arguments).rawValue
        } catch {
            session.report(error)
            return error.exit.rawValue
        }
    }

    static let commands: [(name: String, summary: String)] = [
        ("watch", "start keeping copies of a folder"),
        ("unwatch", "stop watching a folder (its history is kept until it expires)"),
        ("list", "list watched folders"),
        ("status", "show the background agent's state"),
        ("timeline", "list a folder's snapshots, or a file's versions"),
        ("restore", "put paths back as they were at a time or snapshot"),
        ("checkpoint", "record the folder's current state now"),
        ("sessions", "list agent sessions and what each changed"),
        ("hooks", "install or remove the Claude Code hook"),
        ("doctor", "check the installation"),
        ("help", "show help for a command"),
        ("version", "show the version"),
    ]
}

/// One invocation: the context, the agent, and whether output is JSON.
struct Session {
    var context: CLIContext
    var agent: any AgentRequesting
    var json: Bool

    static let requestTimeout: Duration = .seconds(15)
    static let longTimeout: Duration = .seconds(24 * 3_600)

    /// Prompts may be shown and answered: standard input and standard error are terminals and the
    /// output is not JSON.
    var isTerminal: Bool { context.isInteractive && !json }

    func dispatch(_ arguments: [String]) async throws(CLIError) -> ExitCode {
        guard let command = arguments.first, command != "--json" else {
            if json { throw .usage("name a command; run `agentundo help`") }
            context.out(Help.overview)
            return arguments.isEmpty ? .usage : .success
        }
        let rest = Array(arguments.dropFirst())
        switch command {
        case "help", "--help", "-h":
            let topic = rest.first { !$0.hasPrefix("-") }
            guard let topic else { context.out(Help.overview); return .success }
            guard let text = Help.command[topic] else { throw .usage("no command named \(topic); run `agentundo help`") }
            context.out(text)
            return .success
        case "version", "--version": return try await version(rest)
        case "status": return try await status(rest)
        case "list": return try await list(rest)
        case "watch": return try await watch(rest)
        case "unwatch": return try await unwatch(rest)
        case "timeline": return try await timeline(rest)
        case "restore": return try await restore(rest)
        case "checkpoint": return try await checkpoint(rest)
        case "sessions": return try await sessions(rest)
        case "hooks": return try hooks(rest)
        case "doctor": return try await doctor(rest)
        default: throw .usage("unknown command \(command); run `agentundo help`")
        }
    }

    // MARK: Plumbing

    private func parse(_ command: String, _ arguments: [String], flags: Set<String> = [],
                       options: Set<String> = []) throws(CLIError) -> ParsedArguments? {
        let parsed = try ArgumentSpec(flags: flags.union(["--json", "--help"]), options: options).parse(arguments)
        if parsed.flag("--help") {
            context.out(Help.command[command] ?? Help.overview)
            return nil
        }
        return parsed
    }

    private func call(_ call: AgentCall, timeout: Duration = Session.requestTimeout) async throws(CLIError)
        -> AgentResponse
    {
        do {
            return try await agent.request(call, timeout: timeout)
        } catch {
            throw CLIError(error)
        }
    }

    private func unexpected(_ response: AgentResponse) -> CLIError {
        CLIError(exit: .failure, code: "bad_reply", message: "the background agent sent an unexpected reply: \(response)")
    }

    private var paths: PathResolver { PathResolver(currentDirectory: context.currentDirectory, home: context.home) }
    private var times: TimeParser { TimeParser(now: context.now(), timeZone: context.timeZone) }

    private func shown(_ path: String) -> String { Format.path(path, home: context.home) }
    private func word(_ path: String) -> String { Format.shellWord(path, home: context.home) }
    private func when(_ date: Date) -> String {
        "\(Format.absolute(date, timeZone: context.timeZone)), \(Format.ago(date, now: context.now()))"
    }

    /// A folder or a path in one that may still exist: resolved with `realpath` if it does, else
    /// as far as it exists.
    private func target(_ typed: String) throws(CLIError) -> String {
        do {
            return try paths.existing(typed)
        } catch where error.exit == .refused {
            return try paths.maybeMissing(typed)
        }
    }

    func report(_ error: CLIError) {
        if json {
            context.out(JSONOutput.failure(error))
        } else {
            context.err("agentundo: \(error.message)\n")
        }
    }

    private func emit<T: Encodable>(_ result: T, text: () -> String?) {
        if json {
            context.out(JSONOutput.success(result))
        } else if let text = text() {
            context.out(text)
        }
    }

    // MARK: version, status, list

    private func version(_ arguments: [String]) async throws(CLIError) -> ExitCode {
        guard try parse("version", arguments) != nil else { return .success }
        struct Result: Encodable {
            var version: String
            var protocolVersion: Int
            var agent: AgentHello?
            var agentProblem: String?
        }
        var result = Result(version: context.version, protocolVersion: AgentProtocol.version)
        do throws(CLIError) {
            guard case .hello(let hello) = try await call(.hello, timeout: .seconds(3)) else { throw CLIError(exit: .failure, code: "bad_reply", message: "") }
            result.agent = hello
        } catch {
            result.agentProblem = error.message
        }
        emit(result) {
            var lines = ["agentundo \(result.version) (protocol \(result.protocolVersion))"]
            if let hello = result.agent {
                lines.append("agent \(hello.agentVersion) (protocol \(hello.protocolVersion)), \(hello.state)")
            } else if let problem = result.agentProblem {
                lines.append("agent: \(problem)")
            }
            return lines.joined(separator: "\n")
        }
        return .success
    }

    private func status(_ arguments: [String]) async throws(CLIError) -> ExitCode {
        guard try parse("status", arguments) != nil else { return .success }
        guard case .status(let status) = try await call(.status) else { throw CLIError(exit: .failure, code: "bad_reply", message: "unexpected reply") }
        let exit: ExitCode = status.state == "running" ? .success : .agentUnavailable
        if json {
            // A degraded agent still answers: the result is printed with ok true, and the exit code
            // says the agent is not usable.
            context.out(JSONOutput.success(status))
            return exit
        }
        var lines = ["Agent: \(status.state) (AgentUndo \(status.agentVersion))"]
        if let detail = status.detail { lines.append("  \(detail)") }
        lines.append(status.folders.isEmpty ? "Folders: none watched (agentundo watch <folder>)"
                                            : "Folders: \(status.folders.count) watched")
        for folder in status.folders {
            lines.append("  \(shown(folder.path))  \(folder.state)" + (folder.detail.map { ": \($0)" } ?? ""))
        }
        if let last = status.lastSnapshotAt { lines.append("Last snapshot: \(when(last))") }
        if let free = status.freeBytes { lines.append("Free space on the store's volume: \(Format.bytes(free))") }
        if status.activeAlerts > 0 {
            lines.append("Alerts: \(status.activeAlerts) (open AgentUndo to see them)")
        }
        if let breaker = status.hookBreaker, breaker.isOpen(at: context.now()) {
            lines.append("Claude Code hook: the agent is not answering; checkpoints are being recorded as missed")
        }
        context.out(lines.joined(separator: "\n"))
        return exit
    }

    private func list(_ arguments: [String]) async throws(CLIError) -> ExitCode {
        guard try parse("list", arguments) != nil else { return .success }
        guard case .folders(let folders) = try await call(.listFolders) else { throw CLIError(exit: .failure, code: "bad_reply", message: "unexpected reply") }
        emit(folders) {
            guard !folders.isEmpty else { return "No folders are watched. Start with: agentundo watch <folder>" }
            return folders.map { folder in
                "\(shown(folder.path))  \(folder.state)" + (folder.detail.map { ": \($0)" } ?? "")
                    + "  (since \(Format.short(folder.addedAt, timeZone: context.timeZone)))"
            }.joined(separator: "\n")
        }
        return .success
    }

    // MARK: watch, unwatch

    private func watch(_ arguments: [String]) async throws(CLIError) -> ExitCode {
        guard let parsed = try parse("watch", arguments) else { return .success }
        guard parsed.positionals.count == 1 else { throw .usage("usage: agentundo watch <folder>") }
        let path = try paths.existing(parsed.positionals[0])
        let requestID = UUID().uuidString
        let finished = OSAllocatedUnfairLock(initialState: false)
        let agent = self.agent
        let work = Task { () -> Result<AgentResponse, AgentCallError> in
            defer { finished.withLock { $0 = true } }
            do throws(AgentCallError) {
                return .success(try await agent.request(.watch(path: path, requestID: requestID), timeout: Session.longTimeout))
            } catch {
                return .failure(error)
            }
        }
        context.setInterruptNote("The agent goes on checking \(shown(path)) in the background; `agentundo list` shows it once it is watched.")
        defer { context.setInterruptNote(nil) }
        let started = context.now()
        var askedForPermission = false
        var drewProgress = false
        while !finished.withLock({ $0 }) {
            try? await Task.sleep(for: .milliseconds(500))
            if finished.withLock({ $0 }) { break }
            guard case .progress(let progress?)? = try? await agent.request(.progress(requestID: requestID),
                                                                             timeout: .seconds(2)) else { continue }
            if progress.phase == "waiting_for_permission", !askedForPermission,
               context.now().timeIntervalSince(started) >= 1 {
                askedForPermission = true
                context.err("macOS is asking for permission to let AgentUndo read \(protectedName(path)). Answer the dialog to continue.\n")
            }
            if context.stderrIsTerminal, !json, progress.phase == "copying" || progress.phase == "recording" {
                let seconds = Int(context.now().timeIntervalSince(progress.startedAt))
                let what = progress.phase == "copying" ? "Copying" : "Recording"
                context.err("\r\u{1B}[2K\(what): \(Format.plural(progress.files, "file")), \(Format.bytes(progress.bytes)) (\(seconds) s)")
                drewProgress = true
            }
        }
        if drewProgress { context.err("\r\u{1B}[2K") }
        let response: AgentResponse
        switch await work.value {
        case .success(let value): response = value
        case .failure(.agent(.privacyDenied(_, let message))):
            throw CLIError(exit: .refused, code: "privacy_denied",
                           message: message + " Then run: agentundo watch \(word(path))")
        case .failure(let error): throw CLIError(error)
        }
        guard case .watched(let result) = response else { throw unexpected(response) }
        emit(result) {
            if result.reattached {
                return "Watching \(shown(result.folder.path)) again: its earlier history continues (\(Format.plural(result.files, "changed file")) copied)."
            }
            return "Watching \(shown(result.folder.path)): \(Format.plural(result.files, "file")), \(Format.bytes(result.bytes)) copied in \(String(format: "%.1f", result.seconds)) s."
        }
        return .success
    }

    /// The folder macOS names in its dialog: Desktop, Documents or Downloads, else the folder.
    private func protectedName(_ path: String) -> String {
        for name in ["Desktop", "Documents", "Downloads"]
        where path == context.home + "/" + name || path.hasPrefix(context.home + "/" + name + "/") {
            return name
        }
        return shown(path)
    }

    private func unwatch(_ arguments: [String]) async throws(CLIError) -> ExitCode {
        guard let parsed = try parse("unwatch", arguments, flags: ["--delete-history"]) else { return .success }
        guard parsed.positionals.count == 1 else { throw .usage("usage: agentundo unwatch <folder>") }
        if parsed.flag("--delete-history") {
            throw CLIError(exit: .refused, code: "refused",
                           message: "Deleting a folder's history cannot be undone, so it is done only in the AgentUndo app: open it, select the folder and choose Delete History. `agentundo unwatch <folder>` without --delete-history stops watching and keeps the history until it expires.")
        }
        let path = try target(parsed.positionals[0])
        guard case .unwatched(let at) = try await call(.unwatch(path: path, keepHistory: true)) else {
            throw CLIError(exit: .failure, code: "bad_reply", message: "unexpected reply")
        }
        struct Result: Encodable { var path: String; var unwatchedAt: Date }
        emit(Result(path: path, unwatchedAt: at)) {
            "Stopped watching \(shown(path)). Its history is kept until it expires; watching the folder again before then continues it."
        }
        return .success
    }

    // MARK: timeline, checkpoint

    private func timeline(_ arguments: [String]) async throws(CLIError) -> ExitCode {
        guard let parsed = try parse("timeline", arguments, options: ["--since", "--until", "--limit"]) else {
            return .success
        }
        guard parsed.positionals.count == 1 else { throw .usage("usage: agentundo timeline <folder|path> [--since <time>] [--until <time>] [--limit <n>]") }
        let path = try target(parsed.positionals[0])
        let since = try parsed.value("--since").map { (text) throws(CLIError) in try times.time(text) }
        let until = try parsed.value("--until").map { (text) throws(CLIError) in try times.time(text) }
        var limit = 50
        if let text = parsed.value("--limit") {
            guard let value = Int(text), value > 0, value <= 10_000 else { throw .usage("--limit takes a number from 1 to 10000") }
            limit = value
        }
        let response = try await call(.timeline(path: path, since: since, until: until, limit: limit))
        switch response {
        case .timeline(let timeline):
            emit(timeline) { TimelineText(timeline: timeline, context: context, limit: limit).text }
        case .pathHistory(let history):
            emit(history) { TimelineText.history(history, context: context) }
        default:
            throw unexpected(response)
        }
        return .success
    }

    // MARK: hooks

    private func hooks(_ arguments: [String]) throws(CLIError) -> ExitCode {
        guard let parsed = try parse("hooks", arguments) else { return .success }
        let usage = "usage: agentundo hooks install claude-code | agentundo hooks uninstall claude-code"
        guard parsed.positionals.count == 2, ["install", "uninstall"].contains(parsed.positionals[0]) else {
            throw .usage(usage)
        }
        guard parsed.positionals[1] == "claude-code" else {
            throw .usage("no hook for \(parsed.positionals[1]); only claude-code. " + usage)
        }
        guard let data = context.spoolDirectory else {
            throw CLIError(exit: .failure, code: "no_data_folder", message: "AgentUndo's data folder is not known")
        }
        let path = ClaudeSettingsFile.location(home: context.home, environment: context.environment,
                                               currentDirectory: context.currentDirectory)
        let file = ClaudeSettingsFile(path: path, backupDirectory: data.appendingPathComponent("claude-settings-backups").path)
        let installing = parsed.positionals[0] == "install"
        var executable: String?
        if installing {
            executable = try installedExecutable()
        }
        let outcome: ClaudeSettingsFile.Outcome
        do {
            outcome = try file.update { (root) throws(ClaudeHookSettings.Problem) in
                if let executable {
                    return try ClaudeHookSettings.install(root, command: ClaudeHookSettings.command(for: executable))
                }
                return try ClaudeHookSettings.uninstall(root)
            }
        } catch {
            switch error {
            case .invalidJSON, .unexpected, .tooLarge, .notAFile:
                throw CLIError(exit: .refused, code: "settings_not_understood", message: error.description)
            default:
                throw CLIError(exit: .failure, code: "settings_not_written", message: error.description)
            }
        }
        struct Result: Encodable {
            var settings: String
            var changed: Bool
            var events: [String: ClaudeHookSettings.Change]
            var backup: String?
            var warnings: [String]
        }
        var warnings: [String] = []
        if installing && outcome.hooksDisabled {
            warnings.append("disableAllHooks is true in \(shown(path)): Claude Code runs no hooks until it is removed")
        }
        let result = Result(settings: path, changed: outcome.changed, events: outcome.changes, backup: outcome.backup,
                            warnings: warnings)
        emit(result) {
            var lines: [String] = []
            let place = shown(path) + (outcome.written == path ? "" : " (the file it links to, \(shown(outcome.written)))")
            if installing {
                let events = ClaudeHookSettings.events.map { event in event.matcher.map { "\(event.name) (\($0))" } ?? event.name }
                if !outcome.changed {
                    lines.append("The Claude Code hook is already installed in \(place); nothing changed.")
                } else if outcome.changes.values.contains(.updated) {
                    let old = Set(outcome.previousExecutables).subtracting([executable ?? ""]).sorted().map(shown)
                    lines.append("Updated the Claude Code hook in \(place)"
                                 + (old.isEmpty ? "." : ": it ran \(old.joined(separator: ", ")), now \(shown(executable ?? "")).")
                                 + " Hooks: " + events.joined(separator: ", ") + ".")
                } else {
                    lines.append("Installed the Claude Code hook in \(place): " + events.joined(separator: ", ") + ".")
                }
                if outcome.changed { lines.append("Claude Code sessions already running use it once they are restarted.") }
            } else {
                lines.append(outcome.changed ? "Removed the Claude Code hook from \(place)."
                                             : "The Claude Code hook is not installed in \(place); nothing changed.")
            }
            if let backup = outcome.backup { lines.append("The previous file is backed up at \(shown(backup)).") }
            lines += warnings.map { "warning: " + $0 }
            return lines.joined(separator: "\n")
        }
        return .success
    }

    /// This agentundo, which the hook must run: the one inside AgentUndo.app (`Contents/Helpers`),
    /// with symlinks resolved, so the hook keeps working however the command was reached.
    private func installedExecutable() throws(CLIError) -> String {
        guard let resolved = realpath(context.executablePath, nil) else {
            throw CLIError(exit: .failure, code: "executable_unknown", message: "cannot find this agentundo's own path")
        }
        defer { free(resolved) }
        let path = String(cString: resolved)
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 4, parts[parts.count - 1] == "agentundo", parts[parts.count - 2] == "Helpers",
              parts[parts.count - 3] == "Contents", parts[parts.count - 4].hasSuffix(".app") else {
            throw CLIError(exit: .refused, code: "not_in_app",
                           message: "this agentundo (\(shown(path))) is not the one inside AgentUndo.app; run AgentUndo.app/Contents/Helpers/agentundo hooks install claude-code")
        }
        return path
    }

    private func sessions(_ arguments: [String]) async throws(CLIError) -> ExitCode {
        guard let parsed = try parse("sessions", arguments, options: ["--limit"]) else { return .success }
        guard parsed.positionals.isEmpty else { throw .usage("usage: agentundo sessions [--limit <n>]") }
        var limit = 20
        if let text = parsed.value("--limit") {
            guard let value = Int(text), value > 0, value <= 10_000 else { throw .usage("--limit takes a number from 1 to 10000") }
            limit = value
        }
        let response = try await call(.sessions(limit: limit))
        guard case .sessions(let sessions) = response else { throw unexpected(response) }
        var folders: [Int64: String] = [:]
        if !json, sessions.contains(where: { !$0.folderIDs.isEmpty }), case .folders(let list) = try await call(.listFolders) {
            for folder in list { folders[folder.id] = folder.path }
        }
        emit(sessions) {
            guard !sessions.isEmpty else {
                return "No agent sessions yet. Sessions appear once the Claude Code hook has run."
            }
            var lines: [String] = []
            for session in sessions {
                var counts = ["\(session.hookEvents) hook event\(session.hookEvents == 1 ? "" : "s")"
                              + (session.missedEvents > 0 ? " (\(session.missedEvents) missed)" : "")]
                counts.append("\(session.checkpoints) checkpoint\(session.checkpoints == 1 ? "" : "s")")
                counts.append("\(session.changedPaths) path\(session.changedPaths == 1 ? "" : "s") changed")
                lines.append("\(session.agent) session \(session.sessionID)")
                lines.append("  from \(when(session.firstEventAt)) to \(when(session.lastEventAt))"
                             + (session.startSource.map { " (\($0))" } ?? ""))
                if let cwd = session.cwd { lines.append("  in \(shown(cwd))") }
                lines.append("  " + counts.joined(separator: ", "))
                let names = session.folderIDs.map { folders[$0].map(shown) ?? "folder \($0)" }
                if !names.isEmpty { lines.append("  folders: " + names.joined(separator: ", ")) }
            }
            if sessions.count >= limit { lines.append("(showing \(limit); use --limit for more)") }
            return lines.joined(separator: "\n")
        }
        return .success
    }

    private func checkpoint(_ arguments: [String]) async throws(CLIError) -> ExitCode {
        guard let parsed = try parse("checkpoint", arguments, options: ["--label"]) else { return .success }
        guard parsed.positionals.count == 1 else { throw .usage("usage: agentundo checkpoint <folder|path> [--label <text>]") }
        let path = try target(parsed.positionals[0])
        let response = try await call(.checkpoint(path: path, label: parsed.value("--label"), sessionID: nil, agent: "cli"),
                                      timeout: .seconds(600))
        guard case .checkpoint(let snapshot) = response else { throw unexpected(response) }
        emit(snapshot) {
            "Checkpoint \(snapshot.id) at \(when(snapshot.createdAt))" + (snapshot.label.map { ": \($0)" } ?? "")
                + (snapshot.approximate ? "\n" + Format.approximateNote(snapshot).joined(separator: "\n") : "")
                + "\nRestore to it with: agentundo restore \(word(path)) --at checkpoint:\(snapshot.id)"
        }
        return .success
    }

    // MARK: restore

    private func restore(_ arguments: [String]) async throws(CLIError) -> ExitCode {
        guard let parsed = try parse("restore", arguments, flags: ["--dry-run", "--unlock", "--yes", "-y"],
                                     options: ["--at"]) else { return .success }
        guard !parsed.positionals.isEmpty else { throw .usage("usage: agentundo restore <path>... --at <time|snapshot:id> [--dry-run] [--unlock] [--yes]") }
        guard let at = parsed.value("--at") else {
            throw .usage("say what to restore to with --at, such as --at \"10 minutes ago\" or --at snapshot:12. \(TimeParser.accepted)")
        }
        let target = try times.target(at)
        let resolved = try parsed.positionals.map { (typed) throws(CLIError) in try paths.maybeMissing(typed) }
        let yes = parsed.flag("--yes") || parsed.flag("-y")
        // `cli_terminal` only when the user answers the prompts; `--yes` (in a terminal or not) is `cli`.
        let initiator = isTerminal && !yes ? "cli_terminal" : "cli"

        let response = try await call(.previewRestore(RestoreRequest(paths: resolved, target: target, initiator: initiator)),
                                      timeout: .seconds(600))
        guard case .restorePreview(let preview) = response else { throw unexpected(response) }
        let text = PreviewText(preview: preview, target: target, context: context, unlock: parsed.flag("--unlock"))
        if !json { context.out(text.text) }

        struct Result: Encodable {
            var preview: RestorePreviewInfo
            var dryRun: Bool
            var applied: RestoreResultInfo?
            var undoCommand: String?
        }
        if parsed.flag("--dry-run") {
            if json { context.out(JSONOutput.success(Result(preview: preview, dryRun: true))) }
            else { context.out("Dry run: nothing was changed.") }
            return .success
        }
        if preview.actions.isEmpty {
            if json { context.out(JSONOutput.success(Result(preview: preview, dryRun: false))) }
            guard preview.cannot.isEmpty else {
                throw CLIError(exit: .refused, code: "nothing_restorable", message: "Nothing can be restored (see above).")
            }
            if !json { context.out("Already as it was: nothing to restore.") }
            return .success
        }
        let restorable = preview.actions.filter { parsed.flag("--unlock") || !$0.locked }
        let deletions = restorable.filter { $0.kind == "delete" }.count
        if !yes {
            guard isTerminal else {
                throw CLIError(exit: .notConfirmed, code: "not_confirmed",
                               message: "Nothing was restored: without a terminal to confirm in, add --yes to apply this restore.")
            }
            context.err("Apply \(Format.plural(restorable.count, "change"))? [y/N] ")
            let answer = await context.readLine()?.trimmingCharacters(in: .whitespaces).lowercased()
            guard answer == "y" || answer == "yes" else {
                throw CLIError(exit: .notConfirmed, code: "not_confirmed", message: "Nothing was restored.")
            }
            if deletions > 0 {
                context.err("This deletes \(Format.plural(deletions, "item")) that did not exist then. Type \(deletions) to confirm: ")
                guard await context.readLine()?.trimmingCharacters(in: .whitespaces) == String(deletions) else {
                    throw CLIError(exit: .notConfirmed, code: "not_confirmed", message: "Nothing was restored.")
                }
            }
        }
        context.setInterruptNote("The restore goes on in the background; `agentundo timeline \(word(preview.folderPath))` shows it when it is done.")
        defer { context.setInterruptNote(nil) }
        let applied = try await call(.confirmRestore(RestoreConfirm(planHash: preview.planHash, allowDeletes: true,
                                                                    unlockLocked: parsed.flag("--unlock"),
                                                                    initiator: initiator)),
                                     timeout: Session.longTimeout)
        guard case .restoreResult(let result) = applied else { throw unexpected(applied) }
        let undo = "agentundo restore " + resolved.map(word).joined(separator: " ") + " --at before-restore:\(result.beforeSnapshotID)"
        if json {
            context.out(JSONOutput.success(Result(preview: preview, dryRun: false, applied: result, undoCommand: undo),
                                           ok: result.isComplete, exitCode: result.isComplete ? nil : ExitCode.partial.rawValue))
        } else {
            var lines = ["Restored \(Format.plural(result.restored.count, "item"))."]
            if !result.notRestored.isEmpty {
                lines.append("Not restored (\(result.notRestored.count)):")
                lines += result.notRestored.sorted(by: Format.finderOrder).prefix(200).map { "  \($0)" }
                if result.notRestored.count > 200 { lines.append("  … and \(result.notRestored.count - 200) more (--json lists them all)") }
            }
            // The preview showed the gap notice and the notes about undoing; these are the ones for now.
            lines += result.notes.filter { $0 != result.gapNotice }.map { "Note: \($0)" }
            lines.append("To undo this restore: \(undo)")
            context.out(lines.joined(separator: "\n"))
        }
        return result.isComplete ? .success : .partial
    }

    // MARK: doctor

    private func doctor(_ arguments: [String]) async throws(CLIError) -> ExitCode {
        guard try parse("doctor", arguments) != nil else { return .success }
        var checks: [DoctorCheck] = []
        var exit = ExitCode.success
        do throws(CLIError) {
            let response = try await call(.doctor)
            guard case .doctor(let agentChecks) = response else { throw unexpected(response) }
            checks = agentChecks
        } catch {
            checks.append(DoctorCheck(name: "agent", ok: false, detail: error.message))
            exit = .agentUnavailable
        }
        checks.append(commandOnPath())
        checks.append(hookBreakerCheck())
        let (hook, installation) = claudeHookCheck()
        checks.append(hook)
        checks.append(await claudeSessionCheck(installation: installation, agentAnswered: exit == .success))
        if exit == .success, checks.contains(where: { !$0.ok }) { exit = .failure }
        if json {
            context.out(JSONOutput.success(checks, ok: exit == .success, exitCode: exit == .success ? nil : exit.rawValue))
        } else {
            context.out(checks.map { "\(!$0.ok ? "FAIL" : $0.warning ? "warn" : "ok  ") \(shown($0.name)): \($0.detail)" }
                .joined(separator: "\n"))
        }
        return exit
    }

    /// Whether Claude Code's settings run this app's agentundo for each of our hook events.
    private func claudeHookCheck() -> (DoctorCheck, ClaudeHookHealth.Installation) {
        let path = ClaudeSettingsFile.location(home: context.home, environment: context.environment,
                                               currentDirectory: context.currentDirectory)
        let file = ClaudeSettingsFile(path: path, backupDirectory: "")
        let settings: Result<ClaudeJSON?, ClaudeSettingsFile.Problem>
        do { settings = .success(try file.readOnly()) } catch { settings = .failure(error) }
        let current = try? installedExecutable()  // nil: not inside the app, so the right path is not known
        return ClaudeHookHealth.hookCheck(settingsPath: path, settings: settings, current: current, shown: shown)
    }

    /// Claude Code sessions in the last 24 hours that the agent never heard from. Reads only the
    /// names and modification times of the transcripts in Claude Code's projects folder. Run only
    /// when the hook is installed as it should be (otherwise the hook check already says why) and
    /// the agent answers; a warning, never a failure.
    private func claudeSessionCheck(installation: ClaudeHookHealth.Installation, agentAnswered: Bool) async -> DoctorCheck {
        let name = ClaudeHookHealth.sessionCheckName
        guard context.checkClaudeSessions else { return DoctorCheck(name: name, ok: true, detail: "not checked: turned off") }
        guard installation == .current else {
            return DoctorCheck(name: name, ok: true, detail: "not checked: the hook is not installed as it should be")
        }
        guard agentAnswered else { return DoctorCheck(name: name, ok: true, detail: "not checked: the agent did not answer") }
        let now = context.now()
        let configDirectory = ClaudeSettingsFile.configDirectory(home: context.home, environment: context.environment,
                                                                 currentDirectory: context.currentDirectory)
        // Sessions before the hook was installed never ran it: look no further back than the
        // settings file's last change (stat follows a symlinked file).
        var since = now.addingTimeInterval(-ClaudeHookHealth.sessionWindow)
        var info = stat()
        if stat(configDirectory + "/settings.json", &info) == 0 {
            since = max(since, Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                                    + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9))
        }
        let scan: ClaudeHookHealth.Scan
        do {
            scan = try ClaudeHookHealth.scanTranscripts(projectsDirectory: configDirectory + "/projects", since: since)
        } catch {
            return DoctorCheck(name: name, ok: true, detail: "cannot read \(shown(configDirectory + "/projects")): \(error.localizedDescription)",
                               warning: true)
        }
        let until = now.addingTimeInterval(-ClaudeHookHealth.sessionGrace)
        var known: Set<String> = []
        if !scan.transcripts.isEmpty {
            do throws(CLIError) {
                guard case .sessions(let sessions) = try await call(.sessions(limit: 10_000)) else {
                    return DoctorCheck(name: name, ok: true, detail: "not checked: the agent gave an unexpected answer", warning: true)
                }
                known = Set(sessions.map { $0.sessionID.lowercased() })
            } catch {
                return DoctorCheck(name: name, ok: true, detail: "not checked: \(error.message)", warning: true)
            }
        }
        let silent = ClaudeHookHealth.sessionsWithoutHooks(scan.transcripts, known: known, since: since, until: until)
        let checked = scan.transcripts.filter { $0.modified <= until }.count
        return ClaudeHookHealth.sessionCheck(silent: silent, checked: checked, unreadable: scan.unreadable,
                                             setting: context.claudeSessionCheckOff, when: when, shown: shown)
    }

    /// The hook's circuit breaker, read from its file: open means the agent stopped answering hooks.
    private func hookBreakerCheck() -> DoctorCheck {
        let name = "Claude Code hook"
        guard let directory = context.spoolDirectory else {
            return DoctorCheck(name: name, ok: true, detail: "no spool folder known; not checked")
        }
        let state = HookBreaker(directory: directory).read()
        let now = context.now()
        if state.isOpen(at: now), let until = state.openUntil {
            return DoctorCheck(name: name, ok: false, detail: """
                the agent did not answer \(state.consecutiveTimeouts) hooks in a row: checkpoints are recorded as \
                missed without asking it until \(when(until)), then it is asked again
                """)
        }
        if state.consecutiveTimeouts >= HookBreaker.threshold {
            return DoctorCheck(name: name, ok: false, detail: "the agent stopped answering hooks; the next hook asks it again")
        }
        if state.consecutiveTimeouts > 0 {
            return DoctorCheck(name: name, ok: true, detail: "the agent answered late \(state.consecutiveTimeouts) time(s) in a row recently")
        }
        return DoctorCheck(name: name, ok: true, detail: "the agent answers hooks")
    }

    /// Which `agentundo` the shell finds first on PATH, and whether it is this one.
    private func commandOnPath() -> DoctorCheck {
        let me = Self.realPath(context.executablePath) ?? context.executablePath
        for directory in context.path.split(separator: ":").map(String.init) where !directory.isEmpty {
            let candidate = directory + "/agentundo"
            guard access(candidate, X_OK) == 0 else { continue }
            let real = Self.realPath(candidate) ?? candidate
            if real == me {
                return DoctorCheck(name: "command on PATH", ok: true, detail: "\(shown(candidate)) is this program")
            }
            return DoctorCheck(name: "command on PATH", ok: false,
                               detail: "\(shown(candidate)) comes first on PATH but is \(shown(real)), not \(shown(me))")
        }
        return DoctorCheck(name: "command on PATH", ok: false,
                           detail: "agentundo is not on PATH; link it with: ln -s \(word(me)) ~/.local/bin/agentundo (and add ~/.local/bin to PATH)")
    }

    static func realPath(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }
}
