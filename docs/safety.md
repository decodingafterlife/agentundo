# Safety rules

These rules come before every feature. Every rule (`R1`, `R2`, ...) and every row of the test
matrix (`M01`, `M02`, ...) has a stable ID: IDs are never renumbered or reused, and a row that is
dropped keeps its ID retired. Each one is covered by at least one automated test
that names it with the `safety` trait, for example
`@Test("Rule 2: latest copy never pruned", .safety("R2", "M23"))`. The "Safety coverage" unit test
fails if any rule or row has no test and no deferred marker, or if a test names an ID this document
does not have. A rule or row whose feature is not built yet is listed under "Deferred coverage" with
that feature; the check prints these, and a release build fails while any remain.

## Rules

- **R1.** **Never delete or modify a file in a watched folder except during a restore the user confirmed.**
  Watching, copying and cleanup only read watched folders and write inside the store.
- **R2.** **Always hold a copy of the latest version of every watched file that exists.**
  Cleanup may remove old copies, never the newest copy of an existing file, and never a copy that
  any remaining entry still refers to (renamed folders share copies).
- **R3.** **Every restore is undoable.** Before a file is replaced, its current version is copied and
  recorded as a snapshot labelled "before restore".
- **R4.** **The hook never blocks the agent indefinitely.** `agentundo hook claude-code` always
  exits 0 and prints nothing to stdout. It waits for a complete checkpoint (every change made
  before it recorded) for at most 2 s: usually tens of milliseconds. The agent waits at most
  150 ms for the checkpoint's marker and 2 s in all; past either, it records the checkpoint at
  once, marked approximate. If the agent has not answered within 2.25 s, the hook records a missed
  checkpoint (session id, time, label only) in the local spool file instead, so the gap is visible
  later; the hook never runs longer than 2.3 s.
- **R5.** **Copies keep metadata.** Permissions, ACLs, extended attributes, symlinks (as links, not
  followed), the modification date (`mtime`, restored with `utimensat`) and the creation date
  (`btime`, restored with `setattrlist` `ATTR_CMN_CRTIME`) are preserved. The inode change time
  (`ctime`) is used only for change detection and cannot be restored. Anything that cannot be
  preserved is flagged in the timeline. A restore gives files and folders exactly the extended
  attributes and ACL they had (removing the ones added since), Finder tags included. Extended
  attributes macOS writes by itself are not compared and are left as they are on folders:
  `com.apple.lastuseddate#PS` (written when an app opens the item), `com.apple.quarantine`
  (Gatekeeper: never removed or added by a restore), `com.apple.macl` and `com.apple.provenance`
  (maintained and protected by the system). A file restored for another change comes back as its
  copy is.
- **R6.** **Fail loudly.** If watching stops, events are dropped without a rescan, the disk has under 2 GB
  free, changes cannot be copied because the disk is full, a Claude Code session ran with no hook
  events, or checkpoints were missed while the agent was not running, the menu-bar icon turns amber
  with the reason. The CLI `doctor` command reports the same checks.
- **R7.** **No file names, paths, contents or commands leave the Mac.** Network use is limited to update
  checks and license activation/validation.
- **R8.** **Tests never touch real user folders.** They run in temporary directories and on a temporary
  APFS disk image that is detached and deleted afterwards. Cleanup of images left by crashed test
  runs only touches `<temp>/agentundo-tests-<pid>-<uuid>` images whose process is no longer running,
  never an image in use.
- **R9.** **No feedback loop with the store.** The agent refuses to watch a folder that contains the store
  or lies inside it, and always ignores the store path, whatever the ignore rules say.
- **R10.** **Ignore rules only narrow what is copied.** Changing the rules never records a deletion: a path
  that becomes ignored keeps its history. A restore never deletes, replaces or creates a path the
  folder's current ignore rules match; it only touches paths the history covers that are not
  ignored. Tests: `rule10_ruleChangesNeverRecordDeletions` (adding a rule records nothing, a full
  rescan records no deletion for ignored files, removing a rule copies only the newly included
  paths) and `ignoredNeverOpened` (an ignored folder is never opened); the restore half gets its
  `rule10_` test with the restore executor.

## Test matrix

| ID | Case | Expected |
| --- | --- | --- |
| M01 | Edit a file, restore to before the edit | Byte-identical to the original (SHA-256) |
| M02 | Delete a file, restore | File back with original permissions and dates |
| M03 | `rm -rf` a folder with 1,000 files, restore | All files back, identical hashes |
| M04 | Rename a file, restore to before | Old name back, new name kept as a separate file |
| M05 | Replace a file with a symlink | Restore brings back the file, not the link target |
| M06 | Binary file (100 MB) edited | Copy uses near-zero extra space until it diverges |
| M07 | Event burst (10,000 changes in 5 s) | No missed files; settles and copies once |
| M08 | Dropped events flag (`UserDropped`, `KernelDropped`, `EventIdsWrapped`) | Folder rescanned, nothing missed; renames found by the rescan are paired |
| M09 | `MustScanSubDirs` on a subfolder | That subtree captured; nothing else |
| M10 | One edit on a live FSEvents stream (rule 9) | Exactly one snapshot; the events of our own clones record nothing more over the next 5 s; no rescan, bounded captures |
| M11 | Coalesced or reordered events (create + rename + edit + delete in one event per path) | History equals the disk afterwards; renames paired by inode |
| M12 | Rename (file, folder of 200 files, rename plus edit), including a folder renamed or moved elsewhere in the tree while a capture of paths inside it runs | Deletion with `moved_to`, new entry with `moved_from` and its own new clone. A capture that finds a folder above its paths gone records no deletions for it: it captures again from the deepest folder still there, then from the whole folder if paths are still deleted without a new name, so the renames pair; a widened capture during a pending checkpoint still keeps changes after its marker out of it |
| M13 | Look-alikes that are not renames: identical twin files (one renamed, one deleted), halves in different captures, swaps, editor saves, several new hard links, rename to an ignored name | Never paired wrongly; twin pairing follows the inode |
| M14 | Case-only rename, or an event path in another Unicode form | Recorded with the exact on-disk bytes, one path, no deletion |
| M15 | Changes made while the agent was stopped (volume with FSEvents history) | Replayed from the saved event ID and recorded once, trigger `rescan`; no full rescan |
| M16 | Changes made while stopped, and the saved event history cannot be used (disk image without a volume UUID, changed UUID, saved ID newer than current) | Full rescan at start finds every change |
| M17 | Agent killed with SIGKILL after events arrived, before they were recorded | After restart: crashed gap, no pending row, every change recorded once, history equals the disk |
| M18 | Capture fails (clone error) | Paths kept; retried until it succeeds; folder shown as failing meanwhile |
| M19 | Watched folder moved away, then back | `folder_missing` alert, no deletions recorded, history kept; rescanned when the same folder is back |
| M20 | Another folder appears at the watched path | `folder_replaced` alert; nothing of it recorded |
| M21 | Agent stops cleanly, or is killed | Next start records a `stopped` gap from the stop, or a `crashed` gap from the last heartbeat |
| M22 | Restore to a time inside a gap | Warning: AgentUndo was not running from X to Y; restores the last state recorded before the gap |
| M23 | Cleanup after 31 days (simulated clock) | Old copies gone, latest copy of every file kept |
| M24 | Cleanup with no license key / with a key that cannot be verified | 7-day window / 30-day window |
| M25 | A copy a previewed restore needs is pruned before confirmation | Restore refuses ("plan changed, review again"); nothing on disk or in the history changes |
| M26 | Restore and cleanup started together | Run one after the other; both succeed; every remaining copy present |
| M27 | Store copy missing, of another kind or size, or in an unreadable store folder | Missing and damaged flagged `missing_copy` with an alert; unreadable ones left unjudged |
| M28 | Agent killed after prune, before copies are deleted | Next start deletes them; no pending rows; every referenced copy present |
| M29 | Under 2 GB free on the store's volume | `disk_low` alert at every check, even when cleanup frees nothing; early cleanup at most hourly |
| M30 | Integrity check fails | No cleanup, no backup of the damaged history; recovery; the recovered history is checked next |
| M31 | File unchanged for 60 days, deleted yesterday, cleanup runs (free and Pro) | Still restorable to before the deletion |
| M32 | Folder renamed, then 31 days (Pro) or 8 days (free) pass, cleanup runs | Copies shared with the new path kept; the new path restores with identical hashes |
| M33 | Names differing only in case or Unicode normalization | Treated as one path exactly when the volume does (case-insensitive and case-sensitive APFS); the stored name keeps its exact bytes through store and restore |
| M34 | Restore when the file changed since | Current version copied first; restore undoable |
| M35 | Restore an edited file (mode, flags, ns dates, xattrs, ACL) | All back; undo restores the edited version |
| M36 | Folder restore with creates, replaces and deletes | Deletions need their own confirmation; deleted items saved first; undo brings them back |
| M37 | Dry run, with and without pending watcher changes | Nothing changes on disk (ctime included); no `pending_restores`, `before_restore` or `restore` records |
| M38 | Folder changed after the preview | Restore refused (plan hash), nothing written, the new file kept |
| M39 | File changed between the "before restore" copy and its replacement | Skipped and reported; newer version kept |
| M40 | Restore with ignored paths now (also in a folder created after the time) (`rule10_restoreNeverTouchesIgnoredPaths`) | Ignored paths untouched; their folder kept and reported |
| M41 | Folder replaced by a symlink to outside; symlink items | Nothing written outside; links restored as links |
| M42 | Names in another Unicode form or case now | Restored with the exact bytes they had |
| M43 | `uchg` file or folder; read-only file; read-only folder | Skipped unless unlocking confirmed (then flags put back); read-only file replaced; read-only folder reported |
| M44 | Current file with a "deny delete" ACL (replaced, or created after the time) | Skipped like `uchg`; with unlocking, ACL cleared after the capture; undo brings the file and its ACL back |
| M45 | `schg`/`sappnd` item, item or folder of another owner (planner, injected metadata) | Reported as "cannot", never replaced or deleted; a folder holding one is kept |
| M46 | Copy missing, dataless or unreadable at the time | Reported; current file untouched |
| M47 | Folder to file, file to folder, file to symlink | Replaced by a swap; undo works |
| M48 | A restore step fails | Partial report, `restore_incomplete` alert, undo works |
| M49 | Agent killed mid-restore (after saving, after k changes, before recording) | No path present both before and at the target ever missing; next start removes temporary items, raises `restore_interrupted`, nothing pending; undo restores the state before |
| M50 | Restore under a running watcher | No `.agentundo-restore-` path ever recorded; nothing more recorded over 5 s |
| M51 | Hook with agent not running | Exits 0 within 2.3 s, prints nothing, appends one missed-checkpoint line |
| M52 | Several hooks write missed checkpoints at once | Every record present and intact, one per line, none interleaved (records near the 512-byte limit) |
| M53 | Missed-checkpoint label or session id too long, or containing newlines | Record still one valid JSON line of at most 512 bytes |
| M54 | Symlink planted at the spool path | Not followed; nothing written through it |
| M55 | Agent starts with a missed-checkpoint spool | Each line recorded once, alert raised, spool deleted after commit |
| M56 | Missed-checkpoint spool over 1 MB, or unwritable | Hook still exits 0 within 2.3 s; spool-full alert |
| M57 | Hook with malformed JSON | Exits 0, logs the error |
| M58 | iCloud dataless file (`SF_DATALESS`) in a watched folder | Not downloaded, not copied; flagged in the timeline |
| M59 | Watch a folder that contains the store, or one inside it (also through a symlink) | Refused with a clear error; nothing copied |
| M60 | Store copies that are `uchg`, have a "deny delete" ACL, or sit in a read-only folder | Cleanup and the startup check delete them; a folder copy that stays keeps its mode, flags and ACL |
| M61 | A stored symlink (locked) points at a `uchg` file in the watched folder; cleanup and the startup check run | The symlink copy is deleted; the real file's flags, mode, ACL, contents and change time are unchanged |
| M62 | The store | Named `.noindex` (Spotlight skips it) and carries a sticky Time Machine exclusion |
| M63 | Ignored folder that cannot be read (mode 000) | Never opened; nothing under it copied or reported |
| M64 | A rule is added for files that have history, then a full rescan | No deletion recorded; their history stays |
| M65 | A rule is removed | Newly included paths copied in one baseline snapshot; nothing else recorded, no deletions |
| M66 | Restore a folder that has ignored paths (present now, or with history from before the rule) | Ignored paths are not deleted, replaced or created |
| M67 | Unreadable file or folder in a watched folder | Recorded as `unreadable` with no copy; the rest is copied |
| M68 | FIFO, or another volume mounted inside the folder | Skipped and reported; nothing below the mount is read |
| M69 | Agent killed with SIGKILL while copying, or after publishing and before recording | After restart: no `.partial` folder, no pending row, no row pointing at a missing copy; the baseline can be taken again |
| M70 | Watch a folder on another volume than the store | Refused with a clear error; nothing copied |
| M71 | Clone fails with `EXDEV` or `ENOTSUP` | Reported as an error; no full copy is made |
| M72 | Restore a file | `mtime` and `btime` match the original; `ctime` not compared |
| M73 | Agent dies after each step of writing a snapshot (pending row, copies, rename, record) | Startup leaves no row pointing at a missing or `.partial` copy; leftovers of the unrecorded snapshot removed; recorded snapshot complete |
| M74 | Agent dies after each step of cleanup (rows removed and copies queued, files deleted) | Startup finishes the deletion; copies an entry still refers to (renamed paths) are kept |
| M75 | Unknown folder planted in the store | Kept on every start, reported with its size in an alert |
| M76 | Recorded snapshot's directory missing | Entries flagged `missing_copy`, kept; alert |
| M77 | History migrated by a newer version | Refused before any write: file, content and store unchanged |
| M78 | Garbage written into the middle of the history (disk image) | Damage reported, newest good backup restored, damaged file kept, store unchanged byte for byte, snapshots unknown to the backup kept and reported |
| M79 | A checkpoint while a capture is running and more changes wait (also two checkpoints at once, and a capture that outlasts the deadline) | The checkpoint includes every change whose event precedes its marker, even while a capture is running; past its deadline it is recorded as approximate, never as complete |
| M80 | A path changes after a checkpoint's marker before it is copied (also: the checkpoint's limit passes while a capture runs, then `rm -rf` of a folder with an earlier edit) | The checkpoint never includes a change made after its marker: it is marked approximate, lists those paths and shows them at their last version recorded before the marker; the later changes are recorded after it |
| M81 | Random changes (writes, appends, deletions, renames over files and by case or Unicode form, folders created, renamed and removed, kind changes, modes, dates, xattrs, symlinks) beside ignored `node_modules` and `*.tmp`, with restores of the folder or one item to random checkpoints, and undos (seeded; new seeds nightly) | Each restore gives exactly the state at its checkpoint, never touches an ignored path (same item, inode and change time), and its undo gives back the state before |
| M82 | Extended attributes or ACL of a folder, or of a file whose data did not change, added, changed or removed since the time (Finder tags included); a system-maintained attribute written by opening the item | Exactly the ones it had then; system-maintained attributes (`com.apple.lastuseddate#PS`, `com.apple.quarantine`, `com.apple.macl`, `com.apple.provenance`) are not listed as changes and are left as they are on folders; a change after the preview is refused |
| M83 | The store's volume fills up during a capture or the first copy of a newly watched folder | Nothing half-made or degraded is recorded (no copy without its metadata, no partial snapshot, the history passes its integrity check); the folder shows as failing and a `capture_failed` alert (reason `disk_full`) is raised; a refused `watch` says the disk is full and the folder stays watched; once there is space every change, or the baseline, is recorded once |
| M84 | Agent killed while creating its history (first start, or a new history after a recovery) at any point: between any two commits, or while SQLite switches the new file to WAL mode | The next start opens it and completes it, never refuses it: a new history is built under a temporary name and put in place whole, and leftovers of an unfinished creation (exactly their name pattern) are removed. Files at the history's place that AgentUndo did not make whole (an empty file, a WAL or journal without its database, a file with tables but without our application id) are refused, unchanged |
| M85 | Agent killed with SIGKILL right after any durable step (an item copied, a publish, a commit, a change made by a restore, a copy deleted) of a baseline, capture, restore or cleanup, or at a random time | After restart: nothing unrecognised, pending or half-made; every recorded snapshot is exactly the folder when it was taken; every referenced copy is present; the history passes its integrity check and, after a rescan, equals the disk; a restore never leaves a path missing that existed before and at its target, nor a temporary item |
| M86 | A second agent started on the same data folder while one runs (launchd and a manual start, or a new agent while the old one is still stopping) | It takes nothing over: the data folder's lock is taken before the history is opened, so the second opens and writes nothing (no startup check, no cleanup of temporary files, no store work), reports "another AgentUndo agent is running" and retries; the first keeps working, and the second starts once the first has stopped |
| M87 | The agent hangs: it accepts hook calls and never answers | After three hook timeouts in a row, hooks record their checkpoint as missed at once, in under 50 ms, without asking the agent, for five minutes; then the next hook asks again: an answer closes it, a timeout opens it again. Shared by every hook process (a locked read-modify-write of a small file; unreadable means closed); `status` and `doctor` report it |
| M88 | The agent has just started (login, restart, update) when the first hook asks for a checkpoint | Each folder's event stream is warmed up with one marker (waited for at most 2 s) before the folder reports watching, so the first hook checkpoint is complete, not approximate; a checkpoint asked for during the warm-up waits for it within its own deadline |
| M89 | A command the agent runs contains a secret (an exported API key, a token flag, an Authorization header, a password in a URL, a known token format) | The checkpoint label ("before: <command>"), shown in the timeline, the sessions list and the app and kept in the history and the missed-checkpoint spool, has the secret masked as `****` before it is shortened, so no part of it is shown; the command itself is never changed. Masking errs towards too much (a UUID, a header value after AUTH). Not caught: a secret with `/` or `+` (base64) and no telling name, flag or header, or one under 32 characters with no known prefix |
| M90 | Installing or removing the Claude Code hook edits the user's Claude Code settings file, which holds their other hooks and settings | Only our own entries are added, updated in place or removed; nothing else is changed, removed or reordered, and our handlers are never added to someone else's group. A file that is not strict JSON, or has unexpected types where our entries go, is refused and left byte for byte as it is. The file is backed up first (the newest five kept, in our data folder, mode 0600); the new text goes to a temporary file beside it that replaces it only if the file has not changed since it was read (otherwise everything is read and done again, and after three tries nothing is written); a symlinked file is written through its link, the link kept; the file's mode is kept |
| M91 | The installed Claude Code hook no longer runs this app's `agentundo` (the app was moved or a copy elsewhere installed it), lost one of its events, or Claude Code's `disableAllHooks` is set: Claude Code's changes would get no checkpoints, with no error shown in AgentUndo | `doctor` fails, naming the path the hook runs and this app's path, the missing event, or `disableAllHooks`, and says how to fix it (`agentundo hooks install claude-code`); a hook not installed at all is a warning. A copy of `agentundo` outside AgentUndo.app reports the path without judging it |
| M92 | Claude Code sessions run without sending the hook any event (started with `--bare`, in a folder whose workspace trust was not accepted, or with `disableAllHooks` in a project, local or managed settings file), so their changes have no checkpoints | `doctor` warns (it does not fail) about sessions of the last 24 hours, since the settings file last changed and older than two minutes, that the agent never heard of, and names those three causes. It reads only the names and modification times of the transcripts in Claude Code's projects folder: no transcript is opened, no symlink followed, and a project folder it cannot open is named, never taken as empty. Only when the hook is installed as it should be and the agent answers; the user can turn it off |
## Deferred coverage

Rules and rows below wait for a feature that is not built yet. Tests already written for part of
them still name the ID.

- R6: the menu-bar app's amber status and the check for a Claude Code session without hook events
