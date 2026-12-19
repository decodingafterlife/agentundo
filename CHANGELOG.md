# Changelog

## Unreleased

- Project started: spec, safety rules and plan.
- Project skeleton: XcodeGen project with the menu-bar app, background agent (XPC service) and
  `agentundo` CLI; `UndoKit` engine package with Swift Testing tests; CI on macOS.
- Missed-checkpoint spool writer: the hook can record a checkpoint the agent did not answer in time
  as one private, size-capped JSON line, safe with concurrent writers.
- Test seams: engine locations and wall clock are injected; integration tests run on temporary APFS
  disk images that are cleaned up even after a crashed test run.
- History database: folders, snapshots and entries with paths compared the way APFS compares names,
  indexed queries for "a path at a time", "a folder at a time" and "an agent run's changes", and
  retention per license that never removes the latest version or a copy a renamed folder still
  uses.
- History crash safety: snapshots are recorded only after their copies are complete, and the
  startup check removes only what the history lists as in progress; unknown data in the store is
  kept and reported with its size. A history written by a newer version is left untouched; a damaged
  one is set aside and replaced from a daily backup.
- Snapshot store and ignore rules: watching a folder copies it as APFS clones (never full copies)
  with its permissions, dates, extended attributes, ACLs, flags and symlinks; later captures copy
  only what changed and record what was deleted. Folders on another volume or file system, or
  containing or inside AgentUndo's own data, are refused. iCloud placeholders are flagged and never
  downloaded; unreadable items are flagged. Ignore rules follow a `.gitignore` subset per folder,
  starting from defaults for dependency and cache folders. The store is kept out of Spotlight and
  Time Machine, and locked copies are removed without touching what their symlinks point to.
- Watcher: watched folders are followed with FSEvents; changes are recorded once they settle (or at
  once for a checkpoint), renames are recorded as moves, and names keep their exact on-disk
  spelling. After a restart, changes made meanwhile are replayed from the saved event position, or
  found by a full rescan when that position cannot be trusted; dropped events also trigger a rescan.
  A watched folder that disappears is reported and never recorded as deleted. Times when AgentUndo
  was not running are recorded, so a restore to such a time can say so.
- Restore: a file, a set of paths or a whole folder goes back to how it was at a time or a
  snapshot. A dry run shows every change first and writes nothing; deletions, and unlocking locked
  files or files whose ACL denies deletion, need their own confirmation, and the restore refuses to
  run if the folder changed since the preview. The current state is always saved first, so every restore can be undone. Files are put
  in place atomically under a temporary name, with their permissions, flags, dates, extended
  attributes and ACLs; names keep their exact bytes; ignored paths and symlinked folders are never
  touched. Anything that cannot be restored is reported with the reason, and a restore interrupted by
  a crash is cleaned up and reported at the next start.
- Cleanup: history older than the restore window (7 days Free, 30 days Pro) is removed daily, and
  store copies no remaining version uses are deleted; the latest version of every file is always
  kept. Without a license key the Free window applies; with a key that cannot be checked, the Pro
  window is kept. Every stored copy is checked daily and missing or damaged ones are reported. A
  checked backup of the history follows each cleanup, the history's full integrity check runs
  weekly, and low disk space (under 2 GB) is always reported.
- Agent engine: starts in a fixed order (history check, interrupted restores, pending deletions,
  the gap since the last run, missed checkpoints from the hook's spool, then each folder on its
  own), stops cleanly on SIGTERM after recording pending changes, records nothing as a gap while
  the Mac sleeps, never downloads iCloud placeholders, and recovers a history that SQLite reports
  as damaged while running. One XPC request type with a protocol version, so mismatched builds say
  so clearly. Unwatching keeps a folder's history until it expires; watching the same folder again
  before then reattaches it. A checkpoint the hook could not deliver becomes an approximate label
  on the newest snapshot from before it was asked for, so restoring to it brings back what the
  command then changed. Spooled checkpoints carry the session's working directory, so the label
  goes on the watched folder it was for.
- The agent runs the engine: it stops cleanly on logout or shutdown, records pending changes
  before sleep, and is listed as AgentUndo in Login Items. Developer scripts install the Debug
  build in ~/Applications and register it, uninstall it (optionally forgetting privacy answers or
  deleting the data folder), and measure the agent at rest.
- Command-line tool: `agentundo watch`, `unwatch`, `list`, `status`, `timeline`, `restore`,
  `checkpoint`, `doctor`, `help` and `version`, with `--json` output and documented exit codes
  (docs/cli.md). Restore takes paths and a time ("2 minutes ago", "yesterday 14:00", ISO 8601) or a
  snapshot, checkpoint or before-restore id, shows a preview, asks in a terminal or needs `--yes`
  without one, and prints the command that undoes it. Watching shows progress, refuses folders
  inside or containing a watched folder, and checks that macOS allows reading the folder before
  copying anything. Paths are matched to their watched folder even through symlinks or another
  spelling. The timeline lists gaps in recording while the folder was watched (a brief one as a
  restart) and a single file's versions; paths are listed in Finder's order. The dev install links
  the tool into ~/.local/bin. The Xcode build has no warnings.
- Checkpoints include changes made just before them: each folder's event stream also watches a
  marker folder, and a checkpoint waits for its own marker to come through (about 25 ms). A
  checkpoint from the Claude Code hook waits at most 100 ms; past that it is recorded and marked
  approximate in the timeline. A stop flushes the same way instead of waiting 300 ms. FSEvents
  latency is now 0.02 s.
- Recording thousands of changed paths at once (an `npm install`) no longer takes minutes of CPU:
  checking for deletions sorted the folder's whole history once per path.
- Safety rules and test matrix published in `docs/safety.md` with stable IDs; every rule and row
  names the tests that cover it, a unit test fails if one has none (features not built yet are
  marked deferred and fail a release), and new tests cover rule 1 (the engine never changes a
  watched folder outside a restore), rule 7 (no network use) and two restore cases.
- Checkpoints include every change made before them, even while a long capture is running, and
  never a change made after them: a path changed after the checkpoint before it could be copied is
  shown at its last version before it and listed, and the checkpoint is marked approximate. The
  Claude Code hook now waits up to 2 s for a complete checkpoint (usually about 20 ms). A stop,
  sleep or restore likewise waits until every change made before it is recorded.
- A restore gives folders, and files whose data did not change, exactly the extended attributes
  and ACL they had, removing ones added since (Finder tags included). Attributes macOS writes by
  itself when an item is opened are not shown as changes and are left alone on folders; a file
  that was only opened is no longer listed in a restore preview.
- Kills at every durable step: a test helper kills itself right after its n-th copy, publish,
  commit, restore change or deletion in a baseline, capture, restore or cleanup (or at a random
  time), and every restart is audited: nothing half-made, every snapshot exactly the folder when it
  was taken, every copy present, nothing lost by a restore. Seeded steps on push, every step nightly.
- `agentundo hooks install claude-code` adds the hook to Claude Code's settings (and `uninstall`
  removes it): other hooks and settings are left as they are, the file is backed up first, and a
  file that is not valid JSON is refused. Run it again after moving the app to update the path.
- A capture of a folder that was itself renamed (as when over 5,000 changes collapse to their
  top-level folder) records the rename instead of deleting and recreating every file under it.
- Speed tests check CPU time (user + system) instead of wall-clock time, which slow CI disks
  inflate: an attempt over its CPU limit runs once more, and the test fails only if both are over.
  A generous wall-clock limit still catches hangs, and every attempt prints both times. Tests of a
  deadline (the hook giving up in time) still measure wall-clock time. The current macOS (macos-26)
  now runs in the nightly workflow only, unit tests included, so push CI waits for fewer runners.
- `agentundo doctor` checks the Claude Code hook: it fails if the installed hook runs another copy
  of `agentundo` than this app's (the app was moved), lacks one of its events, or if
  `disableAllHooks` is set. It warns about Claude Code sessions of the last 24 hours that sent the
  hook no event (`--bare`, workspace trust not accepted, `disableAllHooks` in another settings
  file), reading only the names and dates of Claude Code's session files; a setting turns that off.
- Checkpoint labels made from commands mask likely secrets (secret-named variables and flags,
  Authorization and Bearer values, URL passwords, known token formats, long key-like strings).
- An approximate checkpoint keeps why it is approximate (a marker that came late, lost events, a
  later event or change, or changes not recorded by its deadline); `agentundo timeline` shows the
  codes next to "approximate".
- `agentundo sessions` lists Claude Code sessions: when each ran, its hook events (missed ones
  too), its checkpoints and folders, and how many paths changed in those folders while it ran.
- The first hook checkpoint after the agent starts (login, restart, update) is complete: each
  folder's event stream is warmed up before the folder reports watching.
- The hook has a circuit breaker: after three timeouts in a row it records checkpoints as missed
  at once, without waiting for the agent, for five minutes; then it asks again. `status` and
  `doctor` say when it is open.
- `agentundo hook claude-code`: Claude Code's hook for PreToolUse (Bash, Edit, Write, NotebookEdit),
  SessionStart and Stop. It records a checkpoint in the watched folder holding the edited file, else
  the one holding `cwd`, else every watched folder inside `cwd` ("before: rm -rf dist", "before: Edit
  src/app.swift", "session started (startup)", "after turn"). It always exits 0, never writes to
  stdout, and never runs past 2.3 s (stdin and the agent's answer share the 2.25 s deadline, a
  watchdog exits past the limit); without an answer it spools a missed checkpoint.
- A folder renamed or moved while a capture of paths inside it ran was recorded as its files
  deleted and created again, not renamed (found by the nightly mass rename on a slow runner).
  The capture now widens to the deepest folder still there, then to the whole folder, so the
  renames pair.
- One agent per data folder: the agent takes an exclusive lock in its data folder before it opens
  the history and holds it until it stops. A second agent opens nothing, reports "another
  AgentUndo agent is running" and retries until the first has stopped.
- Kills at random times can be replayed with `UNDO_KILL_AT=<phase>:<fraction>`; the nightly
  summary lists them.
- A nightly workflow runs the safety suite at full size on the minimum supported macOS and the
  release toolchain: bigger trees, new model seeds each night, every kill step and random-time
  kills; the run's summary lists the seeds and kill points to replay.
- A new history (first start, or after a recovery) is built under a temporary name, with every
  migration applied, in WAL mode and marked as ours, then put in place whole. An agent killed while
  SQLite switched the new file to WAL mode left a hot journal that the read-only startup check
  cannot roll back, so every later start failed. The check reads a database without a WAL file as
  immutable (it needs no shared memory then).
- An agent killed during its very first start, between GRDB creating its migrations table and the
  first migration, left a history the next start refused as another application's database, for
  good. A new history is now marked as ours before anything else is written to it.
- A full disk: a capture that fails because the store's volume is full is retried and raises a
  `capture_failed` alert (reason `disk_full`), and nothing is recorded half-made. Before, a
  folder copy whose extended attributes could not be written was recorded without them and stayed
  so until the folder changed. A watch refused for a full disk says so; a folder whose first copy
  fails stays watched and gets its baseline later (it used to be listed but not watched until the
  agent restarted). A checkpoint on a failing folder tries again instead of giving up at once.
  Raising `disk_low` or saving the maintenance times on a full disk no longer stops the early
  cleanup, and `doctor` uses the same low-space threshold as the alert.
- A randomized model test: seeded random changes beside ignored `node_modules` and `*.tmp`, restores
  of the folder or one item to random checkpoints, and undos, each checked against a digest of the
  folder at that checkpoint; ignored paths must be untouched. Fixed seeds on push, new ones nightly.
- End-to-end safety scenarios on a disk image through the real engine: an agent's `rm -rf` through
  the CLI, git checkout and reset, an npm-style install, editor saves, a mass rename, and restore
  followed by undo; each ends with a restore compared byte for byte. Larger sizes run nightly.
