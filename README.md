# AgentUndo (working name)

Undo for AI coding agents on macOS. AgentUndo keeps APFS clone copies of the folders you choose, so
any file changed or deleted by Claude Code, Codex, Cursor, a script or you can be brought back,
including uncommitted and gitignored files that git never saw.

> Status: in development. Not ready for real data yet.

## How it works

- Copies use APFS clones: they take almost no space until a file changes.
- The app watches your folders and copies changed files a second or two after each change.
- A Claude Code hook records a labelled checkpoint before each agent action ("before: rm -rf dist").
- Restore any file, folder or deleted file from a timeline. Every restore can itself be undone.

## Free and Pro

Free: unlimited folders, automatic copies, restore from the last 7 days, Claude Code checkpoints,
CLI, source code.
Pro ($15 once, up to 3 Macs): restore from the last 30 days and undo a whole agent run in one click.

## Privacy

Nothing about your files leaves your Mac. The app connects to the internet only to check for updates
and to activate a Pro license.

## Not a backup

Copies live on the same disk as your files. Keep a real backup (Time Machine or similar) for disk
failure, theft or ransomware.

## License

Apache-2.0. Forks must use a different name and icon.
