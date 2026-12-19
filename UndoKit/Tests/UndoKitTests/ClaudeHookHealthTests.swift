import Darwin
import Foundation
import Testing
@testable import UndoCLI
import UndoIPC
import UndoTestSupport

/// A temporary home with Claude Code's folder, a data folder and two copies of AgentUndo.app;
/// never the real ones.
private struct HealthFixture {
    let root: String
    let home: String
    let data: String
    /// This app's agentundo, and the one of a copy elsewhere (the app before it was moved).
    let executable: String
    let movedFrom: String
    var claude: String { home + "/.claude" }
    var settings: String { claude + "/settings.json" }
    var projects: String { claude + "/projects" }
    let now = Date()

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("claude-health-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        guard let resolved = realpath(base, nil) else { throw POSIXError(.ENOENT) }
        root = String(cString: resolved)
        free(resolved)
        home = root + "/home"
        data = root + "/data"
        executable = root + "/Applications/AgentUndo.app/Contents/Helpers/agentundo"
        movedFrom = root + "/Downloads/AgentUndo.app/Contents/Helpers/agentundo"
        for directory in [home, data, (executable as NSString).deletingLastPathComponent,
                          (movedFrom as NSString).deletingLastPathComponent] {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }
        FileManager.default.createFile(atPath: executable, contents: Data(), attributes: [.posixPermissions: 0o755])
        FileManager.default.createFile(atPath: movedFrom, contents: Data(), attributes: [.posixPermissions: 0o755])
    }

    func remove() {
        // Unreadable folders and files made by a test must not stop the cleanup.
        if let walker = FileManager.default.enumerator(atPath: root) {
            for case let path as String in walker { chmod(root + "/" + path, 0o700) }
        }
        try? FileManager.default.removeItem(atPath: root)
    }

    /// Runs the CLI as `executable` (this app's copy unless given) with an agent that answers
    /// `doctor` and lists `sessions`, or no agent at all.
    func run(_ arguments: [String], executable: String? = nil, sessions: [String] = [], agentDown: Bool = false,
             checkSessions: Bool = true) async -> (code: Int32, out: String, agent: ScriptedAgent) {
        let terminal = FakeTerminal()
        var context = terminal.context(interactive: false, now: now, home: home)
        context.executablePath = executable ?? self.executable
        // On PATH, so the "command on PATH" check passes and the hook checks decide the exit code.
        context.path = ((executable ?? self.executable) as NSString).deletingLastPathComponent
        context.spoolDirectory = URL(fileURLWithPath: data)
        context.checkClaudeSessions = checkSessions
        context.claudeSessionCheckOff = "defaults write test.app CheckClaudeSessionsWithoutHooks -bool false"
        let now = now
        let agent = ScriptedAgent { call in
            if agentDown { return .failure(.unavailable) }
            switch call {
            case .doctor: return .success(.doctor([DoctorCheck(name: "agent", ok: true, detail: "running")]))
            case .sessions:
                return .success(.sessions(sessions.map {
                    SessionInfo(sessionID: $0, agent: "claude-code", firstEventAt: now - 3600, lastEventAt: now - 60, cwd: nil,
                                hookEvents: 3, missedEvents: 0, startSource: "startup", stoppedAt: nil, checkpoints: 1,
                                folderIDs: [], changedPaths: 0)
                }))
            default: return .failure(.badReply)
            }
        }
        let code = await CLI.run(arguments, context: context, agent: agent)
        return (code, terminal.out, agent)
    }

    func install(as executable: String? = nil) async throws {
        let result = await run(["hooks", "install", "claude-code"], executable: executable)
        try #require(result.code == 0, "\(result.out)")
        // As if installed two days ago: the session check looks no further back than this.
        try setModified(settings, now - 2 * 86_400)
    }

    func setModified(_ path: String, _ date: Date) throws {
        let seconds = date.timeIntervalSince1970
        var times = [timeval(tv_sec: Int(seconds), tv_usec: 0), timeval(tv_sec: Int(seconds), tv_usec: 0)]
        guard lutimes(path, &times) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// A session transcript, last written `ago` seconds before now.
    @discardableResult
    func transcript(_ project: String, _ session: String = UUID().uuidString.lowercased(), ago: TimeInterval) throws -> String {
        let folder = projects + "/" + project
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let path = folder + "/" + session + ".jsonl"
        FileManager.default.createFile(atPath: path, contents: Data("{\"type\":\"user\"}\n".utf8))
        try setModified(path, now - ago)
        return session
    }

    func line(_ out: String, _ name: String) -> String {
        out.split(separator: "\n").first { $0.dropFirst(5).hasPrefix(name + ":") }.map(String.init) ?? "(no \(name) line)"
    }
}

@Suite("Claude Code hook health", .timeLimit(.minutes(5)))
struct ClaudeHookHealthTests {
    @Test("doctor: the installed hook must run this app's agentundo for every event; a moved app, a missing event, disableAllHooks or an unreadable file fail",
          .safety("M91"))
    func installedPath() async throws {
        let fixture = try HealthFixture()
        defer { fixture.remove() }
        let name = ClaudeHookHealth.hookCheckName

        var result = await fixture.run(["doctor"])
        #expect(result.code == 0)
        #expect(fixture.line(result.out, name).hasPrefix("warn \(name): the hook is not installed"), "\(result.out)")

        try await fixture.install()
        result = await fixture.run(["doctor"])
        #expect(result.code == 0, "\(result.out)")
        #expect(fixture.line(result.out, name) == "ok   \(name): installed for PreToolUse, SessionStart, Stop, running this app's agentundo")

        // The app was moved: the hook still names the old copy.
        try await fixture.install(as: fixture.movedFrom)
        result = await fixture.run(["doctor"])
        #expect(result.code == ExitCode.failure.rawValue)
        let moved = fixture.line(result.out, name)
        #expect(moved.hasPrefix("FAIL \(name): the hook runs ") && moved.contains("Downloads/AgentUndo.app") && moved.contains("was the app moved?")
                && moved.hasSuffix("To update it: agentundo hooks install claude-code"), "\(moved)")
        try await fixture.install()
        #expect(await fixture.run(["doctor"]).code == 0)

        // Stop removed by hand.
        var text = try String(contentsOfFile: fixture.settings, encoding: .utf8)
        var json = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        var hooks = try #require(json["hooks"] as? [String: Any])
        hooks["Stop"] = nil
        json["hooks"] = hooks
        try JSONSerialization.data(withJSONObject: json).write(to: URL(fileURLWithPath: fixture.settings))
        result = await fixture.run(["doctor"])
        #expect(result.code == ExitCode.failure.rawValue)
        #expect(fixture.line(result.out, name).hasPrefix("FAIL \(name): the hook is missing for Stop"), "\(result.out)")

        try await fixture.install()
        text = try String(contentsOfFile: fixture.settings, encoding: .utf8)
        try Data(text.replacingOccurrences(of: "{\n", with: "{\n  \"disableAllHooks\": true,\n", options: .anchored).utf8)
            .write(to: URL(fileURLWithPath: fixture.settings))
        result = await fixture.run(["doctor"])
        #expect(result.code == ExitCode.failure.rawValue)
        #expect(fixture.line(result.out, name).hasPrefix("FAIL \(name): disableAllHooks is set"), "\(result.out)")

        try Data("{ not json".utf8).write(to: URL(fileURLWithPath: fixture.settings))
        result = await fixture.run(["doctor"])
        #expect(result.code == ExitCode.failure.rawValue)
        #expect(fixture.line(result.out, name).hasPrefix("FAIL \(name): cannot read"), "\(result.out)")
    }

    @Test("doctor run by an agentundo outside AgentUndo.app reports the installed path without judging it")
    func notInsideTheApp() async throws {
        let fixture = try HealthFixture()
        defer { fixture.remove() }
        try await fixture.install()
        let elsewhere = fixture.root + "/bin/agentundo"
        try FileManager.default.createDirectory(atPath: fixture.root + "/bin", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: elsewhere, contents: Data(), attributes: [.posixPermissions: 0o755])
        let result = await fixture.run(["doctor"], executable: elsewhere)
        #expect(result.code == 0)
        let line = fixture.line(result.out, ClaudeHookHealth.hookCheckName)
        #expect(line.hasPrefix("warn ") && line.contains("not compared with the app's copy"), "\(line)")
        #expect(fixture.line(result.out, ClaudeHookHealth.sessionCheckName).hasSuffix("not checked: the hook is not installed as it should be"))
    }

    @Test("a session whose transcript changed in the last 24 hours and that the agent never heard of is a warning naming --bare, workspace trust and disableAllHooks; doctor still succeeds",
          .safety("M92"))
    func sessionsWithoutHooks() async throws {
        let fixture = try HealthFixture()
        defer { fixture.remove() }
        try await fixture.install()
        let known = try fixture.transcript("-Users-me-code-app", ago: 600)
        let silent = try fixture.transcript("-Users-me-code-other", ago: 3600)
        try fixture.transcript("-Users-me-code-other", ago: 30 * 3600)          // more than 24 hours ago
        try fixture.transcript("-Users-me-code-other", ago: 30)                 // too recent: its first hook may be on its way
        try fixture.transcript("-Users-me-code-old", ago: 3 * 86_400)            // before the hook was installed
        // Not session transcripts: other names, a subagent's transcript in a session's folder, a symlink.
        FileManager.default.createFile(atPath: fixture.projects + "/-Users-me-code-app/notes.jsonl", contents: Data())
        let subagents = fixture.projects + "/-Users-me-code-app/\(known)/subagents"
        try FileManager.default.createDirectory(atPath: subagents, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: subagents + "/\(UUID().uuidString.lowercased()).jsonl", contents: Data())
        #expect(symlink(fixture.projects + "/-Users-me-code-other/\(silent).jsonl",
                        fixture.projects + "/-Users-me-code-app/\(UUID().uuidString.lowercased()).jsonl") == 0)

        let result = await fixture.run(["doctor"], sessions: [known.uppercased()])
        #expect(result.code == 0, "\(result.out)")
        let line = fixture.line(result.out, ClaudeHookHealth.sessionCheckName)
        #expect(line.hasPrefix("warn \(ClaudeHookHealth.sessionCheckName): 1 Claude Code session in the last 24 hours sent no hook events"), "\(line)")
        for expected in ["project folder -Users-me-code-other", "--bare", "workspace trust", "disableAllHooks",
                         "To turn this check off: defaults write test.app CheckClaudeSessionsWithoutHooks -bool false"] {
            #expect(line.contains(expected), "\(expected): \(line)")
        }

        let all = await fixture.run(["doctor"], sessions: [known, silent])
        #expect(fixture.line(all.out, ClaudeHookHealth.sessionCheckName)
                == "ok   \(ClaudeHookHealth.sessionCheckName): every Claude Code session in the last 24 hours sent hook events (2)")
    }

    @Test("the session check reads only names and modification times: unreadable transcripts give the same answer, and their contents are never read",
          .safety("M92"))
    func namesAndTimesOnly() async throws {
        let fixture = try HealthFixture()
        defer { fixture.remove() }
        try await fixture.install()
        let session = try fixture.transcript("-p", ago: 3600)
        let path = fixture.projects + "/-p/\(session).jsonl"
        let before = await fixture.run(["doctor"])
        #expect(chmod(path, 0) == 0)
        try fixture.setModified(path, fixture.now - 3600)
        let after = await fixture.run(["doctor"])
        let name = ClaudeHookHealth.sessionCheckName
        #expect(fixture.line(before.out, name) == fixture.line(after.out, name))
        #expect(fixture.line(after.out, name).hasPrefix("warn \(name): 1 Claude Code session"), "\(after.out)")
        // The scan itself: a transcript we may not read is still listed, from its name and time.
        let scan = try ClaudeHookHealth.scanTranscripts(projectsDirectory: fixture.projects, since: fixture.now - 86_400)
        #expect(scan.transcripts.map(\.sessionID) == [session] && scan.unreadable.isEmpty)
    }

    @Test("a project folder that cannot be opened is named in the result, never taken as empty; a missing projects folder is no sessions")
    func unreadableProject() async throws {
        let fixture = try HealthFixture()
        defer { fixture.remove() }
        try await fixture.install()
        var result = await fixture.run(["doctor"])
        #expect(fixture.line(result.out, ClaudeHookHealth.sessionCheckName)
                == "ok   \(ClaudeHookHealth.sessionCheckName): no Claude Code session in the last 24 hours")
        try fixture.transcript("-locked", ago: 3600)
        #expect(chmod(fixture.projects + "/-locked", 0) == 0)
        result = await fixture.run(["doctor"])
        #expect(result.code == 0)
        let line = fixture.line(result.out, ClaudeHookHealth.sessionCheckName)
        #expect(line.hasPrefix("warn ") && line.contains("1 project folder(s) could not be read: -locked"), "\(line)")
    }

    @Test("turned off, or with the agent not answering, the session check reads nothing and asks the agent nothing")
    func notChecked() async throws {
        let fixture = try HealthFixture()
        defer { fixture.remove() }
        try await fixture.install()
        try fixture.transcript("-p", ago: 3600)
        let off = await fixture.run(["doctor"], checkSessions: false)
        #expect(fixture.line(off.out, ClaudeHookHealth.sessionCheckName) == "ok   \(ClaudeHookHealth.sessionCheckName): not checked: turned off")
        #expect(!off.agent.calls.contains { if case .sessions = $0 { true } else { false } })
        let down = await fixture.run(["doctor"], agentDown: true)
        #expect(down.code == ExitCode.agentUnavailable.rawValue)
        #expect(fixture.line(down.out, ClaudeHookHealth.sessionCheckName)
                == "ok   \(ClaudeHookHealth.sessionCheckName): not checked: the agent did not answer")
    }

    @Test("doctor's JSON carries warning; an answer from an older agent without it decodes as no warning")
    func warningField() throws {
        let old = try JSONDecoder().decode(DoctorCheck.self, from: Data(#"{"name":"agent","ok":true,"detail":"running"}"#.utf8))
        #expect(old == DoctorCheck(name: "agent", ok: true, detail: "running"))
        let check = DoctorCheck(name: "n", ok: true, detail: "d", warning: true)
        #expect(try JSONDecoder().decode(DoctorCheck.self, from: JSONEncoder().encode(check)) == check)
    }
}
