/// `agentundo help` and each command's `-h`. The same text is in docs/cli.md.
enum Help {
    static var overview: String {
        var lines = ["""
            agentundo: keep copies of folders and put files back as they were.

            Usage: agentundo <command> [options]

            Commands:
            """]
        for command in CLI.commands {
            lines.append("  " + command.name.padding(toLength: 12, withPad: " ", startingAt: 0) + command.summary)
        }
        lines.append("""

            Every command takes --json (one JSON object on stdout) and -h (help for that command).

            \(times)

            Exit codes:
            """)
        for code in ExitCode.allCases {
            lines.append("  " + String(code.rawValue).padding(toLength: 5, withPad: " ", startingAt: 0) + code.meaning)
        }
        return lines.joined(separator: "\n")
    }

    static let times = """
        Times (for restore --at, timeline --since and --until), in this Mac's time zone:
          "2 minutes ago", "90s ago", "1 hour ago", "3 days ago"
          "today 14:00", "yesterday 14:00", "14:00" (today; a time still to come is refused)
          "2026-12-11 14:00", "2026-12-11T14:00:05+05:30" (ISO 8601; without an offset: local time)
          snapshot:<id>, checkpoint:<id>, before-restore:<id> (restore --at only; ids from timeline)
        A local time that happened twice or never (clock changes) is refused with the choices.
        """

    static let command: [String: String] = [
        "watch": """
            Usage: agentundo watch <folder>

            Starts keeping copies of the folder: copies everything now (a progress line shows how far
            it has got), then every change. The folder must be on the same disk as AgentUndo's data,
            and must not be inside or contain a watched folder. For Desktop, Documents and Downloads,
            macOS asks whether AgentUndo may read the folder; if it is refused, nothing is recorded.
            Ctrl-C stops waiting: the first copy goes on in the background.
            """,
        "unwatch": """
            Usage: agentundo unwatch <folder>

            Stops watching the folder. Its history is kept until it expires, and watching the folder
            again before then continues it. Deleting the history now is done in the AgentUndo app
            (--delete-history is refused here).
            """,
        "list": """
            Usage: agentundo list

            Lists the watched folders and their state.
            """,
        "status": """
            Usage: agentundo status

            Shows whether the background agent is running, the watched folders, the last snapshot and
            the free space. Exits 7 if the agent is not running normally.
            """,
        "timeline": """
            Usage: agentundo timeline <folder|path> [--since <time>] [--until <time>] [--limit <n>]

            For a watched folder: its snapshots (newest first, 50 by default) with their ids, and the
            times when changes were not recorded as they happened. For a path inside one: the
            recorded versions of that path.

            \(times)
            """,
        "hooks": """
            Usage: agentundo hooks install claude-code
                   agentundo hooks uninstall claude-code

            install adds AgentUndo's hook to Claude Code's settings ($CLAUDE_CONFIG_DIR/settings.json,
            else ~/.claude/settings.json; a symlink is followed): before every Bash, Edit, Write and
            NotebookEdit call, at the start of a session and at the end of each turn, it records a
            checkpoint. Run it again after moving AgentUndo.app: it updates the path in place.
            uninstall removes only AgentUndo's entries. Other hooks and settings are never changed,
            removed or reordered; the file is backed up first (the last five, in AgentUndo's data
            folder). A file that is not valid JSON is refused and left as it is.
            """,
        "sessions": """
            Usage: agentundo sessions [--limit <n>]

            Lists agent sessions (Claude Code, through its hook), the newest first (20 by default):
            when each ran, its hook events (missed ones are those the agent did not answer in time),
            its checkpoints, the folders they are in, and how many paths changed in those folders
            between its first and last hook event. Changes made meanwhile by anything else in those
            folders are counted too.
            """,
        "restore": """
            Usage: agentundo restore <path>... --at <time|snapshot:id|checkpoint:id|before-restore:id>
                                    [--dry-run] [--unlock] [--yes]

            Puts the paths (each with everything inside it; the folder itself for the whole folder)
            back as they were at the given time or snapshot. All paths must be in one watched folder.
            First shows what would change. In a terminal it asks before changing anything, and asks
            again, with the number to type, before deleting files that did not exist then.

              --dry-run  show what would change, change nothing
              --yes, -y  do not ask (needed when not run in a terminal, such as from a script)
              --unlock   also restore locked items (removing the lock or deny-delete ACL in the way)

            The current state is saved first: the command to undo the restore is printed at the end.

            \(times)
            """,
        "checkpoint": """
            Usage: agentundo checkpoint <folder|path> [--label <text>]

            Records the watched folder's current state now and prints the checkpoint's id, to restore
            to later with --at checkpoint:<id>.
            """,
        "doctor": """
            Usage: agentundo doctor

            Checks the background agent, each watched folder (watching, on the store's disk), free
            space, which agentundo your shell runs, and the Claude Code hook: that it runs this app's
            agentundo for every event, and (a warning only) that every Claude Code session of the last
            24 hours sent it events. That check reads only the names and dates of Claude Code's
            session files; turn it off with
            defaults write <the app's bundle identifier> CheckClaudeSessionsWithoutHooks -bool false
            """,
        "help": """
            Usage: agentundo help [command]
            """,
        "version": """
            Usage: agentundo version

            Shows this program's version and the background agent's.
            """,
    ]
}
