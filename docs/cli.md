# agentundo command-line tool

`agentundo` is installed inside the app at `AgentUndo.app/Contents/Helpers/agentundo`. Every command
asks AgentUndo's background agent over XPC; the tool never reads the history or the stored copies
itself. `agentundo help` and `agentundo <command> -h` print the same reference as this page.

## Commands

| Command | What it does |
| --- | --- |
| `watch <folder>` | Starts keeping copies of the folder: copies everything now, then every change. |
| `unwatch <folder>` | Stops watching. The history is kept until it expires; watching again before then continues it. |
| `list` | Lists the watched folders and their state. |
| `status` | The agent's state, the watched folders, the last snapshot and the free space. |
| `timeline <folder\|path> [--since T] [--until T] [--limit N]` | A folder's snapshots (newest first, 50 by default) and the gaps in recording while it was watched (a gap under 2 s shows as a restart); for a path inside a folder, that path's versions. |
| `restore <path>... --at <target> [--dry-run] [--unlock] [--yes]` | Puts the paths back as they were. |
| `checkpoint <folder\|path> [--label TEXT]` | Records the folder's state now, including changes made just before, and prints the checkpoint id. |
| `sessions [--limit N]` | Agent sessions (Claude Code), newest first (20 by default): when each ran, its hook events (missed ones too), its checkpoints and folders, and how many paths changed in those folders between its first and last hook event, by anything (the history cannot tell who made a change). |
| `hooks install\|uninstall claude-code` | Adds AgentUndo's hook to Claude Code's settings (`$CLAUDE_CONFIG_DIR/settings.json`, else `~/.claude/settings.json`), or removes it. Other hooks and settings are never changed or reordered; the file is backed up first (the last five, in AgentUndo's data folder); a file that is not valid JSON is refused. Run install again after moving the app: it updates the path. |
| `doctor` | Checks the agent, each folder, the free space, which `agentundo` the shell runs, and the Claude Code hook (see below). Fails on a problem; a warning alone does not fail it. |
| `help [command]`, `version` | Help and versions (this tool's and the agent's). |

Every command takes `--json` and `-h`.

### watch

The folder must be on the same disk as AgentUndo's data (`~/Library/Application Support/AgentUndo`)
and must not be inside or contain a watched folder (checked by device and inode, so a symlink or
another spelling of the same path is caught). While the first copy runs, a progress line shows the
files and bytes copied. Ctrl-C stops waiting; the copy goes on in the background.

For a folder in Desktop, Documents or Downloads, macOS asks whether AgentUndo may read it; the tool
says so if the dialog is still open after a second. If the answer is Don't Allow, nothing is recorded
and the command exits 4 with where to allow it (System Settings → Privacy & Security → Files &
Folders → AgentUndo) and the command to run again.

### restore

Each path is restored with everything inside it; the watched folder's own path restores the whole
folder. All paths must be in one watched folder. A path that no longer exists is fine: the part
that exists is resolved (symlinks included), the rest is used as typed, and the last component is
never followed (restoring a symlink restores the link).

Targets for `--at`:

- a time: `"2 minutes ago"`, `"90s ago"`, `"1 hour ago"`, `"3 days ago"`, `"today 14:00"`,
  `"yesterday 14:00"`, `"14:00"`, `"2026-12-11 14:00"`, `"2026-12-11T14:00:05+05:30"`. Times
  without an offset are in the Mac's time zone. A time in the future, a bare number, a day or month
  name, and a local time that happened twice or never (clock changes) are refused with a suggestion.
  The time used is printed with its offset and how long ago it was.
- `snapshot:<id>`: any snapshot from the timeline.
- `checkpoint:<id>`: refused if that snapshot is not a checkpoint.
- `before-restore:<id>`: the snapshot a restore saved first; restoring to it undoes that restore.

The preview lists what would be brought back, replaced, deleted (items that did not exist then) or
given back their permissions and dates, what cannot be restored and why, and any gap warning. Paths
are listed in Finder's order (`file2` before `file10`). Long lists stop at 200 lines (`--json` has
them all, in the agent's order).

Confirmation:

- `--dry-run` only shows the preview (exit 0). If nothing differs: "Already as it was" (exit 0).
- In a terminal (standard input and standard error are terminals, and `--json` is not given), the
  tool asks `Apply N changes? [y/N]`, then, if files would be deleted, asks for their number.
- `--yes` (or `-y`) skips the questions, in a terminal or not; the preview and the undo command are
  still printed. Without a terminal, `--yes` is required: otherwise nothing is restored and the
  command exits 3.
- Locked items (`uchg`, or an ACL that denies deleting) are skipped unless `--unlock` is given.

The current state is saved before anything changes, and the result ends with the command that
undoes the restore: `agentundo restore <paths> --at before-restore:<id>`.

### doctor and the Claude Code hook

`doctor` fails if the installed hook runs another copy of `agentundo` than this app's (after the
app was moved: run `agentundo hooks install claude-code` again), lacks one of its events, or if
Claude Code's `disableAllHooks` is set; a hook that is not installed is a warning.

It also warns about Claude Code sessions of the last 24 hours that sent the hook no event, so their
changes have no checkpoints. Claude Code runs no hooks when started with `--bare`, in a folder
whose workspace trust has not been accepted, or when `disableAllHooks` is set in any of its
settings files. The check reads only the names and modification times of the session files in
Claude Code's `projects` folder, never their contents. To turn it off:

```sh
defaults write io.github.decodingafterlife.agentundo CheckClaudeSessionsWithoutHooks -bool false
```

## Output

Text goes to standard output; errors, prompts and progress go to standard error. With `--json`,
standard output is one JSON object:

```json
{"schema":1,"ok":true,"result":{...}}
{"schema":1,"ok":false,"error":{"code":"not_confirmed","message":"..."},"exitCode":3}
```

Dates are ISO 8601 in UTC with milliseconds. A partial restore is `"ok":false` with its `result`
and `"exitCode":5`.

## Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Success (also a dry run, or nothing to restore) |
| 1 | Unexpected failure |
| 2 | Bad arguments, or a time that cannot be read, is ambiguous or is in the future |
| 3 | Not confirmed: answered no, or `--yes` missing without a terminal |
| 4 | Refused: not watched, outside the restore window, privacy denied, overlapping folders, deleting history |
| 5 | Restore incomplete: some paths were not restored (the undo command is printed) |
| 6 | The folder changed since the preview, or the preview expired: run the command again |
| 7 | The background agent is not reachable, not ready, or a different version |
| 130 | Interrupted (Ctrl-C) |

Deleting a folder's history cannot be undone, so it is done only in the AgentUndo app:
`unwatch --delete-history` is refused (exit 4).

## Putting agentundo on PATH

Link the tool into a folder on your PATH, for example:

```sh
mkdir -p ~/.local/bin
ln -s /Applications/AgentUndo.app/Contents/Helpers/agentundo ~/.local/bin/agentundo
```

and add `~/.local/bin` to PATH in `~/.zprofile` if it is not there. `agentundo doctor` reports
which `agentundo` your shell finds first.
