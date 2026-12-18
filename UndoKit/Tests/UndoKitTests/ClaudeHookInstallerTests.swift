import Darwin
import Foundation
import Testing
@testable import UndoCLI
import UndoIPC

/// A temporary home, data folder and AgentUndo.app with its agentundo; never the real ones.
private struct InstallFixture {
    let root: String
    let home: String
    let data: String
    let executable: String
    var settings: String { home + "/.claude/settings.json" }
    var backups: String { data + "/claude-settings-backups" }
    var command: String { "'\(executable)' hook claude-code" }

    init(appName: String = "AgentUndo.app") throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("claude-hooks-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        // Resolved (/var is /private/var): the installer writes resolved paths.
        guard let resolved = realpath(base, nil) else { throw POSIXError(.ENOENT) }
        root = String(cString: resolved)
        free(resolved)
        home = root + "/home"
        data = root + "/data"
        executable = root + "/Applications/\(appName)/Contents/Helpers/agentundo"
        for directory in [home, data, (executable as NSString).deletingLastPathComponent] {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }
        FileManager.default.createFile(atPath: executable, contents: Data())
    }

    func remove() { try? FileManager.default.removeItem(atPath: root) }

    func run(_ arguments: [String], environment: [String: String] = [:], executable: String? = nil)
        async -> (code: Int32, out: String, err: String)
    {
        let terminal = FakeTerminal()
        var context = terminal.context(interactive: false, home: home)
        context.executablePath = executable ?? self.executable
        context.spoolDirectory = URL(fileURLWithPath: data)
        context.environment = environment
        let code = await CLI.run(arguments, context: context, agent: ScriptedAgent { _ in .failure(.badReply) })
        return (code, terminal.out, terminal.err)
    }

    func write(_ text: String, to path: String? = nil, mode: mode_t = 0o600) throws {
        let path = path ?? settings
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        chmod(path, mode)
    }

    func read(_ path: String? = nil) throws -> String {
        try String(contentsOfFile: path ?? settings, encoding: .utf8)
    }

    func backupNames() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: backups)) ?? []).sorted()
    }

    /// Files in the settings folder other than the settings file (temporary files left behind).
    func strays() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: home + "/.claude")) ?? []).filter { $0 != "settings.json" }
    }
}

private func ourGroups(_ command: String) -> String {
    """
        "PreToolUse": [
          {
            "matcher": "Bash|Edit|Write|NotebookEdit",
            "hooks": [
              {
                "type": "command",
                "command": "\(command)",
                "timeout": 5
              }
            ]
          }
        ],
        "SessionStart": [
          {
            "hooks": [
              {
                "type": "command",
                "command": "\(command)",
                "timeout": 5
              }
            ]
          }
        ],
        "Stop": [
          {
            "hooks": [
              {
                "type": "command",
                "command": "\(command)",
                "timeout": 5
              }
            ]
          }
        ]
    """
}

/// A user's settings with hooks of their own (two-space layout, as Claude Code writes it).
private let userSettings = """
    {
      "model": "opus",
      "permissions": {
        "allow": [
          "Bash(npm test:*)"
        ],
        "deny": []
      },
      "hooks": {
        "PreToolUse": [
          {
            "matcher": "Bash",
            "hooks": [
              {
                "type": "command",
                "command": "~/bin/lint-guard.sh",
                "timeout": 10
              }
            ]
          }
        ],
        "PostToolUse": [
          {
            "matcher": "Edit|Write",
            "hooks": [
              {
                "type": "command",
                "command": "prettier --write \\"$CLAUDE_FILE\\""
              }
            ]
          }
        ]
      },
      "env": {
        "LOG_LEVEL": "debug",
        "RATIO": 1.50,
        "NAME": "café é 😀\\t"
      }
    }

    """

@Suite("Claude Code settings JSON", .timeLimit(.minutes(5)))
struct ClaudeJSONTests {
    @Test("written back as read: member order, number text, escapes, Unicode, nesting; the file's own indent")
    func roundTrip() throws {
        let text = #"{"b":1,"a":[1.50,-0,2e10,true,false,null,"x\"y\\z\n\u0001é😀"],"c":{"z":{},"y":[]}}"#
        let value = try ClaudeJSON.parse(Data(text.utf8))
        #expect(value.serialized(indent: "") .replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: ": ", with: ":")
                == #"{"b":1,"a":[1.50,-0,2e10,true,false,null,"x\"y\\z\n\u0001é😀"],"c":{"z":{},"y":[]}}"#)
        #expect(try ClaudeJSON.parse(Data(value.serialized().utf8)) == value)
        #expect(ClaudeJSON.indent(of: "{\n    \"a\": 1\n}") == "    " && ClaudeJSON.indent(of: "{\n\t\"a\": 1\n}") == "\t")
        #expect(ClaudeJSON.indent(of: "{}") == "  ")
        let user = try ClaudeJSON.parse(Data(userSettings.utf8))
        #expect(user.serialized() + "\n" == userSettings)
    }

    @Test("strict: comments, trailing commas, single quotes, bare words, leading zeros, raw control characters, bad escapes, invalid UTF-8, text after the value, deep nesting are refused")
    func strict() {
        for text in [#"{"a":1,}"#, "{\"a\":1 // note\n}", "{'a':1}", "{a:1}", "[NaN]", "[01]", "[1.]", "[-]", "[\"a\u{01}\"]",
                     #"["\x"]"#, #"["\u12G4"]"#, "{\"a\":1} x", "{", "[1,]", "", String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000)] {
            #expect(throws: ClaudeJSON.ParseError.self, "\(text.prefix(30))") { try ClaudeJSON.parse(Data(text.utf8)) }
        }
        #expect(throws: ClaudeJSON.ParseError.self) { try ClaudeJSON.parse(Data([0x7B, 0x22, 0xFF, 0x22, 0x3A, 0x31, 0x7D])) }
        let deep = String(repeating: "[", count: ClaudeJSON.maximumDepth) + String(repeating: "]", count: ClaudeJSON.maximumDepth)
        #expect((try? ClaudeJSON.parse(Data(deep.utf8))) != nil)
        #expect((try? ClaudeJSON.parse(Data("{\"a\":\n  [1,\n  x]}".utf8))) == nil)
        do {
            _ = try ClaudeJSON.parse(Data("{\"a\":\n  [1,\n  x]}".utf8))
        } catch {
            #expect(error.line == 3 && error.column == 3, "\(error)")
        }
    }

    @Test("our command quotes the path; only commands running an agentundo with hook claude-code are ours")
    func ours() {
        let path = "/Users/o'neil/Apps/AgentUndo.app/Contents/Helpers/agentundo"
        let command = ClaudeHookSettings.command(for: path)
        #expect(command == #"'/Users/o'\''neil/Apps/AgentUndo.app/Contents/Helpers/agentundo' hook claude-code"#)
        #expect(ClaudeHookSettings.executable(inOurCommand: command) == path)
        #expect(ClaudeHookSettings.executable(inOurCommand: "/opt/AgentUndo.app/Contents/Helpers/agentundo hook claude-code")
                == "/opt/AgentUndo.app/Contents/Helpers/agentundo")
        for other in ["~/bin/lint-guard.sh", "agentundo hook claude-code", "'/x/agentundo' hook claude-code --x",
                      "'/x/notagentundo' hook claude-code", "/x/agentundo hook claude", "rm -rf / ; /x/agentundo hook claude-code"] {
            #expect(ClaudeHookSettings.executable(inOurCommand: other) == nil, "\(other)")
        }
    }
}

@Suite("Claude Code hook installer", .timeLimit(.minutes(5)))
struct ClaudeHookInstallerTests {
    @Test("no settings file: created (folder 0700, file 0600) with our three groups", .safety("M90"))
    func createsFile() async throws {
        let fixture = try InstallFixture()
        defer { fixture.remove() }
        let result = await fixture.run(["hooks", "install", "claude-code"])
        #expect(result.code == 0, "\(result.err)")
        #expect(try fixture.read() == "{\n  \"hooks\": {\n" + ourGroups(fixture.command) + "\n  }\n}\n")
        var info = stat()
        #expect(stat(fixture.settings, &info) == 0 && info.st_mode & 0o777 == 0o600)
        #expect(stat(fixture.home + "/.claude", &info) == 0 && info.st_mode & 0o777 == 0o700)
        #expect(result.out.contains("Installed the Claude Code hook in ~/.claude/settings.json: PreToolUse (Bash|Edit|Write|NotebookEdit), SessionStart, Stop."))
        #expect(fixture.backupNames().isEmpty && fixture.strays().isEmpty)
    }

    @Test("a file with other hooks and settings: ours are appended, nothing else changes or moves; the old file is backed up; its mode is kept",
          .safety("M90"))
    func mergesIntoExisting() async throws {
        let fixture = try InstallFixture()
        defer { fixture.remove() }
        try fixture.write(userSettings, mode: 0o644)
        let result = await fixture.run(["hooks", "install", "claude-code"])
        #expect(result.code == 0, "\(result.err)")
        let user = try ClaudeJSON.parse(Data(userSettings.utf8))
        let written = try ClaudeJSON.parse(Data(try fixture.read().utf8))
        // Everything the user had is there, in order; PreToolUse gained our group after theirs.
        guard case .object(let before) = user, case .object(let after) = written else { Issue.record(); return }
        #expect(after.map(\.key) == before.map(\.key))
        for member in before where member.key != "hooks" { #expect(written[member.key] == member.value) }
        guard case .array(let pre)? = written["hooks"]?["PreToolUse"], case .array(let userPre)? = user["hooks"]?["PreToolUse"]
        else { Issue.record(); return }
        #expect(Array(pre.prefix(userPre.count)) == userPre && pre.count == userPre.count + 1)
        #expect(written["hooks"]?["PostToolUse"] == user["hooks"]?["PostToolUse"])
        guard case .object(let events)? = written["hooks"] else { Issue.record(); return }
        #expect(events.map(\.key) == ["PreToolUse", "PostToolUse", "SessionStart", "Stop"])
        // The text differs only by our lines.
        let added = Set(try fixture.read().split(separator: "\n")).subtracting(userSettings.split(separator: "\n"))
        #expect(added.allSatisfy { line in
            ["matcher", "hooks", "type", "command", "timeout", "SessionStart", "Stop", "{", "}", "[", "]"].contains { line.contains($0) }
        })
        var info = stat()
        #expect(stat(fixture.settings, &info) == 0 && info.st_mode & 0o777 == 0o644)
        let backups = fixture.backupNames()
        #expect(backups.count == 1 && result.out.contains("backed up"))
        #expect(try fixture.read(fixture.backups + "/" + backups[0]) == userSettings)
        #expect(stat(fixture.backups + "/" + backups[0], &info) == 0 && info.st_mode & 0o777 == 0o600)
        #expect(fixture.strays().isEmpty)
    }

    @Test("installed again: nothing written; after the app moved: our entries' path is updated in place, nowhere else",
          .safety("M90"))
    func updatesInPlace() async throws {
        let fixture = try InstallFixture()
        defer { fixture.remove() }
        try fixture.write(userSettings)
        _ = await fixture.run(["hooks", "install", "claude-code"])
        var before = stat(), after = stat()
        stat(fixture.settings, &before)
        let again = await fixture.run(["hooks", "install", "claude-code"])
        stat(fixture.settings, &after)
        #expect(again.out.contains("already installed") && before.st_ino == after.st_ino)
        #expect(before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec && fixture.backupNames().count == 1)

        let moved = try InstallFixture(appName: "AgentUndo 2.app")
        defer { moved.remove() }
        let firstText = try fixture.read()
        let update = await fixture.run(["hooks", "install", "claude-code"], executable: moved.executable)
        #expect(update.code == 0 && update.out.contains("Updated the Claude Code hook"), "\(update.out)\(update.err)")
        #expect(update.out.contains("now \(moved.executable)"))
        let expected = firstText.replacingOccurrences(of: "'\(fixture.executable)'", with: "'\(moved.executable)'")
        #expect(try fixture.read() == expected)
    }

    @Test("our handler put in someone else's group by hand: its path is updated there, the group's matcher and other handlers stay; no second copy is added")
    func handlerInAnotherGroup() async throws {
        let fixture = try InstallFixture()
        defer { fixture.remove() }
        let old = "'/Volumes/Old/AgentUndo.app/Contents/Helpers/agentundo' hook claude-code"
        try fixture.write("""
            {
              "hooks": {
                "PreToolUse": [
                  {
                    "matcher": "Bash",
                    "hooks": [
                      {
                        "type": "command",
                        "command": "~/bin/guard.sh"
                      },
                      {
                        "type": "command",
                        "command": "\(old)",
                        "timeout": 30
                      }
                    ]
                  }
                ]
              }
            }

            """)
        _ = await fixture.run(["hooks", "install", "claude-code"])
        let written = try ClaudeJSON.parse(Data(try fixture.read().utf8))
        guard case .array(let pre)? = written["hooks"]?["PreToolUse"], pre.count == 1,
              case .array(let handlers)? = pre[0]["hooks"] else { Issue.record("\(try fixture.read())"); return }
        #expect(pre[0]["matcher"] == .string("Bash"))
        #expect(handlers.count == 2 && handlers[0]["command"] == .string("~/bin/guard.sh"))
        #expect(handlers[1]["command"] == .string(fixture.command) && handlers[1]["timeout"] == .number("30"))
        #expect(written["hooks"]?["SessionStart"] != nil && written["hooks"]?["Stop"] != nil)
    }

    @Test("a settings symlink (dotfiles) is followed: the file it names is written, the link kept; a dangling one gets its file created")
    func followsSymlink() async throws {
        let fixture = try InstallFixture()
        defer { fixture.remove() }
        let dotfiles = fixture.root + "/dotfiles/claude-settings.json"
        try fixture.write(userSettings, to: dotfiles)
        try FileManager.default.createDirectory(atPath: fixture.home + "/.claude", withIntermediateDirectories: true)
        #expect(symlink("../../dotfiles/claude-settings.json", fixture.settings) == 0)
        let result = await fixture.run(["hooks", "install", "claude-code"])
        #expect(result.code == 0 && result.out.contains("the file it links to"), "\(result.out)\(result.err)")
        var info = stat()
        #expect(lstat(fixture.settings, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK)
        #expect(try fixture.read(dotfiles).contains(fixture.command))

        unlink(dotfiles)
        let dangling = await fixture.run(["hooks", "install", "claude-code"])
        #expect(dangling.code == 0, "\(dangling.err)")
        #expect(lstat(fixture.settings, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK)
        #expect(try fixture.read(dotfiles).contains(fixture.command))
    }

    @Test("a file that is not valid JSON, or has unexpected types where our entries go, is refused and left exactly as it is",
          .safety("M90"))
    func refusesWhatItDoesNotUnderstand() async throws {
        let fixture = try InstallFixture()
        defer { fixture.remove() }
        for text in ["{\n  \"model\": \"opus\",\n}\n", "{ // mine\n}", "[]", #"{"hooks": []}"#, #"{"hooks": {"PreToolUse": {}}}"#,
                     #"{"hooks": {"Stop": ["x"]}}"#, #"{"hooks": {"Stop": [{"hooks": {}}]}}"#] {
            try fixture.write(text)
            for command in ["install", "uninstall"] {
                let result = await fixture.run(["hooks", command, "claude-code"])
                if command == "uninstall" && !text.contains("hooks") && text.hasPrefix("{\n") { continue }
                #expect(result.code == ExitCode.refused.rawValue, "\(command) \(text): \(result.out)")
                #expect(result.err.contains("Nothing was changed"), "\(result.err)")
                #expect(try fixture.read() == text)
            }
        }
        #expect(fixture.backupNames().isEmpty && fixture.strays().isEmpty)
    }

    @Test("a change by someone else between our read and our write is never overwritten: read again and merged; if it never settles, nothing is written",
          .safety("M90"))
    func concurrentChange() throws {
        let fixture = try InstallFixture()
        defer { fixture.remove() }
        try fixture.write(#"{"model": "opus"}"#)
        let command = fixture.command
        let settings = fixture.settings
        let edit = { (root: ClaudeJSON) throws(ClaudeHookSettings.Problem) in try ClaudeHookSettings.install(root, command: command) }
        let once = ClaudeSettingsFile(path: settings, backupDirectory: fixture.backups) { attempt in
            if attempt == 0 { try? Data(#"{"model": "sonnet", "theme": "dark"}"#.utf8).write(to: URL(fileURLWithPath: settings)) }
        }
        let outcome = try once.update(edit)
        #expect(outcome.changed)
        let merged = try ClaudeJSON.parse(Data(try fixture.read().utf8))
        #expect(merged["model"] == .string("sonnet") && merged["theme"] == .string("dark") && merged["hooks"] != nil)
        #expect(fixture.strays().isEmpty)

        try fixture.write(#"{"model": "opus"}"#)
        let always = ClaudeSettingsFile(path: settings, backupDirectory: fixture.backups) { attempt in
            try? Data(#"{"model": "attempt \#(attempt)"}"#.utf8).write(to: URL(fileURLWithPath: settings))
        }
        #expect(throws: ClaudeSettingsFile.Problem.keptChanging(path: settings)) { try always.update(edit) }
        #expect(try fixture.read() == #"{"model": "attempt 2"}"#)
        #expect(fixture.strays().isEmpty)
    }

    @Test("uninstall removes only our handlers: a group left empty goes, an event left empty goes, other handlers in a shared group stay",
          .safety("M90"))
    func uninstall() async throws {
        let fixture = try InstallFixture()
        defer { fixture.remove() }
        try fixture.write(userSettings)
        _ = await fixture.run(["hooks", "install", "claude-code"])
        let removed = await fixture.run(["hooks", "uninstall", "claude-code"])
        #expect(removed.code == 0 && removed.out.contains("Removed the Claude Code hook"))
        #expect(try ClaudeJSON.parse(Data(try fixture.read().utf8)) == ClaudeJSON.parse(Data(userSettings.utf8)))
        #expect(try fixture.read() == userSettings)
        let again = await fixture.run(["hooks", "uninstall", "claude-code"])
        #expect(again.out.contains("not installed") && fixture.backupNames().count == 2)

        // Only our groups: the hooks object goes too; a hand-shared group keeps the other handler.
        try fixture.write(#"{"a": 1}"#)
        _ = await fixture.run(["hooks", "install", "claude-code"])
        _ = await fixture.run(["hooks", "uninstall", "claude-code"])
        #expect(try ClaudeJSON.parse(Data(try fixture.read().utf8)) == .object([.init(key: "a", value: .number("1"))]))
        let shared = ClaudeJSON.object([.init(key: "hooks", value: .object([.init(key: "Stop", value: .array([.object([
            .init(key: "hooks", value: .array([ClaudeHookSettings.handler("~/x.sh"), ClaudeHookSettings.handler(fixture.command)])),
        ])]))]))])
        let (left, changes) = try ClaudeHookSettings.uninstall(shared)
        #expect(changes == ["Stop": .removed])
        #expect(left == .object([.init(key: "hooks", value: .object([.init(key: "Stop", value: .array([.object([
            .init(key: "hooks", value: .array([ClaudeHookSettings.handler("~/x.sh")])),
        ])]))]))]))
    }

    @Test("backups: the newest five are kept")
    func backupsKept() async throws {
        let fixture = try InstallFixture()
        defer { fixture.remove() }
        try fixture.write(#"{"n": 0}"#)
        for round in 1...4 {
            _ = await fixture.run(["hooks", "install", "claude-code"])
            _ = await fixture.run(["hooks", "uninstall", "claude-code"])
            try fixture.write(#"{"n": \#(round)}"#)
        }
        let names = fixture.backupNames()
        #expect(names.count == 5)
        #expect(try fixture.read(fixture.backups + "/" + names.last!).contains(#""n": 3"#))
    }

    @Test("CLAUDE_CONFIG_DIR moves the file; disableAllHooks is warned about; a BOM and a missing final newline are kept")
    func configDirAndWarnings() async throws {
        let fixture = try InstallFixture()
        defer { fixture.remove() }
        let config = fixture.root + "/claude-config"
        try fixture.write("\u{FEFF}{\"disableAllHooks\": true}", to: config + "/settings.json")
        let result = await fixture.run(["hooks", "install", "claude-code", "--json"], environment: ["CLAUDE_CONFIG_DIR": config])
        #expect(result.code == 0, "\(result.err)")
        #expect(result.out.contains("disableAllHooks is true") && result.out.contains("\"changed\":true"))
        let bytes = try Data(contentsOf: URL(fileURLWithPath: config + "/settings.json"))
        #expect(bytes.starts(with: [0xEF, 0xBB, 0xBF]) && bytes.last != UInt8(ascii: "\n"))
        #expect(!FileManager.default.fileExists(atPath: fixture.settings))
    }

    @Test("only the agentundo inside AgentUndo.app installs itself; a symlink to it is resolved; others are refused")
    func onlyFromTheApp() async throws {
        let fixture = try InstallFixture()
        defer { fixture.remove() }
        let loose = fixture.root + "/bin/agentundo"
        try FileManager.default.createDirectory(atPath: fixture.root + "/bin", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: loose, contents: Data())
        let refused = await fixture.run(["hooks", "install", "claude-code"], executable: loose)
        #expect(refused.code == ExitCode.refused.rawValue && refused.err.contains("not the one inside AgentUndo.app"))
        #expect(!FileManager.default.fileExists(atPath: fixture.settings))
        let link = fixture.root + "/bin/linked"
        #expect(symlink(fixture.executable, link) == 0)
        let linked = await fixture.run(["hooks", "install", "claude-code"], executable: link)
        #expect(linked.code == 0, "\(linked.err)")
        #expect(try fixture.read().contains(fixture.command))
        for wrong in [["hooks"], ["hooks", "install"], ["hooks", "install", "cursor"], ["hooks", "add", "claude-code"]] {
            #expect(await fixture.run(wrong).code == ExitCode.usage.rawValue, "\(wrong)")
        }
    }
}
