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
