import GRDB

/// The history database schema. One migration per schema change; a migration is never edited once
/// it has shipped.
enum HistorySchema {
    /// `PRAGMA application_id` of our database files ("AUnd").
    static let applicationID: Int32 = 0x4155_6E64

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1", migrate: v1)
        migrator.registerMigration("v2", migrate: v2)
        migrator.registerMigration("v3", migrate: v3)
        migrator.registerMigration("v4", migrate: v4)
        migrator.registerMigration("v5", migrate: v5)
        return migrator
    }

    /// Index names, so tests can check that each query uses the index meant for it.
    enum Index {
        static let snapshotsByFolderTime = "snapshots_by_folder_time"
        static let snapshotsByTime = "snapshots_by_time"
        static let snapshotsBySession = "snapshots_by_session"
        static let entriesBySnapshot = "entries_by_snapshot"
        static let entriesByPath = "entries_by_path"
        static let entriesCurrent = "entries_current"
        static let entriesBySuperseded = "entries_by_superseded"
        static let entriesByStoredPath = "entries_by_stored_path"
        static let sessionsByLastEvent = "sessions_by_last_event"
    }

    /// A checkpoint whose flush gave up waiting for the changes made just before it (the hook's
    /// short budget) is marked approximate: those changes may be in the next snapshot instead.
    static func v2(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE snapshots ADD COLUMN approximate INTEGER NOT NULL DEFAULT 0 CHECK (approximate IN (0, 1))
            """)
    }

    /// A checkpoint lists the paths it shows at an older version because they changed after its
    /// marker before they could be copied (a JSON array of relative paths; NULL: none).
    /// Agent sessions (Claude Code), one row per session id, updated by every hook event the agent
    /// learns of (answered, or later from the missed-checkpoint spool), so a session's changes can
    /// be grouped and a session whose hooks never reached the agent can be noticed. Snapshots keep
    /// the prompt (turn) a checkpoint was asked for in.
    /// Why a checkpoint is approximate: per listed path, a JSON object of path to reason codes
    /// (`ApproximateReason` raw values); for one that lists no paths, a single code. NULL: none.
    static func v5(_ db: Database) throws {
        try db.execute(sql: """
            ALTER TABLE snapshots ADD COLUMN approximate_reasons TEXT;
            ALTER TABLE snapshots ADD COLUMN approximate_reason TEXT;
            """)
    }

    static func v4(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE sessions (
              session_id TEXT PRIMARY KEY NOT NULL,
              agent TEXT NOT NULL,
              first_event_at INTEGER NOT NULL,
              last_event_at INTEGER NOT NULL,
              -- From the newest event that gave one.
              cwd TEXT,
              -- The folder holding the session's transcript (its name and date only are ever looked
              -- at, never its contents).
              transcript_dir TEXT,
              -- Every hook event, answered or missed (spooled).
              hook_events INTEGER NOT NULL,
              missed_events INTEGER NOT NULL DEFAULT 0,
              last_prompt_id TEXT,
              -- The newest session start's source: startup, resume, clear, compact or fork.
              start_source TEXT,
              -- The newest end of a turn (Stop).
              stopped_at INTEGER
            ) STRICT;
            CREATE INDEX \(Index.sessionsByLastEvent) ON sessions(last_event_at);
            ALTER TABLE snapshots ADD COLUMN prompt_id TEXT;
            """)
    }

    static func v3(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE snapshots ADD COLUMN approximate_paths TEXT")
    }

    static func v1(_ db: Database) throws {
        try db.execute(sql: "PRAGMA application_id = \(applicationID)")
        try db.execute(sql: """
            CREATE TABLE meta (
              key TEXT PRIMARY KEY NOT NULL,
              value TEXT NOT NULL
            ) STRICT;

            CREATE TABLE folders (
              id INTEGER PRIMARY KEY,
              uuid TEXT NOT NULL UNIQUE,
              path TEXT NOT NULL,
              -- Unique among watched folders (index below): an unwatched folder keeps its row while its
              -- history lasts, and another folder may be watched at its path meanwhile.
              root_key TEXT NOT NULL,
              -- The folder itself (its inode on the store's volume): a different folder at the same
              -- path is not this one.
              root_inode INTEGER,
              -- FSEvents volume UUID and the last event whose changes are recorded: resuming from it
              -- after a restart is only trusted while the volume UUID is the same.
              device_uuid TEXT,
              case_sensitive INTEGER NOT NULL CHECK (case_sensitive IN (0, 1)),
              added_at INTEGER NOT NULL,
              ignore_rules TEXT NOT NULL,
              paused INTEGER NOT NULL DEFAULT 0 CHECK (paused IN (0, 1)),
              last_event_id INTEGER,
              -- Set by unwatch, which supersedes every current entry at this time: the history then
              -- expires with the normal retention. Watching the same folder again (same root inode)
              -- before that clears it and reattaches the history.
              unwatched_at INTEGER
            ) STRICT;
            CREATE UNIQUE INDEX folders_watched_root ON folders(root_key) WHERE unwatched_at IS NULL;

            CREATE TABLE snapshots (
              id INTEGER PRIMARY KEY,
              uuid TEXT NOT NULL UNIQUE,
              folder_id INTEGER REFERENCES folders(id) ON DELETE RESTRICT,
              created_at INTEGER NOT NULL,
              trigger TEXT NOT NULL CHECK (trigger IN
                ('baseline', 'change', 'checkpoint', 'before_restore', 'rescan', 'restore')),
              label TEXT,
              session_id TEXT,
              agent TEXT
            ) STRICT;
            CREATE INDEX \(Index.snapshotsByFolderTime) ON snapshots(folder_id, created_at);
            CREATE INDEX \(Index.snapshotsByTime) ON snapshots(created_at);
            CREATE INDEX \(Index.snapshotsBySession) ON snapshots(session_id, id) WHERE session_id IS NOT NULL;

            CREATE TABLE entries (
              id INTEGER PRIMARY KEY,
              snapshot_id INTEGER NOT NULL REFERENCES snapshots(id) ON DELETE RESTRICT,
              folder_id INTEGER NOT NULL REFERENCES folders(id) ON DELETE RESTRICT,
              rel_path TEXT NOT NULL,
              path_key TEXT NOT NULL,
              kind TEXT NOT NULL CHECK (kind IN ('file', 'dir', 'symlink', 'deleted')),
              moved_from TEXT,
              moved_to TEXT,
              inode INTEGER,
              size INTEGER,
              mode INTEGER,
              bsd_flags INTEGER,
              mtime_sec INTEGER, mtime_nsec INTEGER,
              btime_sec INTEGER, btime_nsec INTEGER,
              ctime_sec INTEGER, ctime_nsec INTEGER,
              link_target BLOB,
              stored_path TEXT,
              issue TEXT CHECK (issue IN ('dataless', 'unreadable', 'metadata_not_preserved', 'missing_copy')),
              superseded_at INTEGER,
              CHECK (kind <> 'deleted' OR (stored_path IS NULL AND moved_from IS NULL)),
              CHECK (kind = 'deleted' OR moved_to IS NULL)
            ) STRICT;
            -- Everything in one snapshot (an agent run's changes); one entry per path per snapshot.
            CREATE UNIQUE INDEX \(Index.entriesBySnapshot) ON entries(snapshot_id, path_key);
            -- A path, or a folder tree, at a snapshot: newest entry with snapshot_id <= S.
            CREATE INDEX \(Index.entriesByPath) ON entries(folder_id, path_key, snapshot_id);
            -- At most one current entry per path.
            CREATE UNIQUE INDEX \(Index.entriesCurrent) ON entries(folder_id, path_key)
              WHERE superseded_at IS NULL;
            -- Cleanup: entries whose path changed again before the retention cutoff.
            CREATE INDEX \(Index.entriesBySuperseded) ON entries(superseded_at)
              WHERE superseded_at IS NOT NULL;
            -- Cleanup: is a store copy still referred to (copies are shared after a rename)?
            CREATE INDEX \(Index.entriesByStoredPath) ON entries(stored_path)
              WHERE stored_path IS NOT NULL;

            CREATE TABLE alerts (
              id INTEGER PRIMARY KEY,
              kind TEXT NOT NULL,
              created_at INTEGER NOT NULL,
              detail TEXT,
              dismissed_at INTEGER
            ) STRICT;

            -- A snapshot being written to the store; its row is committed only once its copies are
            -- complete. Used by the startup check to remove leftovers of an interrupted snapshot.
            CREATE TABLE pending_snapshots (
              uuid TEXT PRIMARY KEY NOT NULL,
              folder_id INTEGER NOT NULL REFERENCES folders(id) ON DELETE RESTRICT,
              started_at INTEGER NOT NULL
            ) STRICT;

            -- A restore that has started and not finished. Once before_snapshot_id is set, files in the
            -- folder may have been changed; if the agent stops before the restore snapshot is recorded
            -- (which deletes this row in its transaction), the next start removes the restore's
            -- temporary items from `directories` (a JSON array of folder-relative paths, "" for the
            -- folder itself) and reports the restore as interrupted.
            CREATE TABLE pending_restores (
              uuid TEXT PRIMARY KEY NOT NULL,
              folder_id INTEGER NOT NULL REFERENCES folders(id) ON DELETE RESTRICT,
              target_snapshot_id INTEGER NOT NULL,
              target_time INTEGER NOT NULL,
              before_snapshot_id INTEGER,
              initiator TEXT NOT NULL CHECK (initiator IN ('cli_terminal', 'cli', 'app', 'mcp')),
              started_at INTEGER NOT NULL,
              directories TEXT NOT NULL
            ) STRICT;

            -- Times changes were not recorded as they happened: the agent was not running (from its last
            -- sign of life, a heartbeat about once a minute or a clean stop, to its next start), history
            -- was lost to a damaged database ('recovered': from the restored backup's last sign of life),
            -- or one folder was not watched ('unwatched', with folder_id). Changes made then were found
            -- afterwards, without their intermediate versions; a restore to a time inside a gap warns.
            CREATE TABLE gaps (
              id INTEGER PRIMARY KEY,
              started_at INTEGER NOT NULL,
              ended_at INTEGER NOT NULL,
              kind TEXT NOT NULL CHECK (kind IN ('stopped', 'crashed', 'recovered', 'unwatched')),
              folder_id INTEGER REFERENCES folders(id) ON DELETE CASCADE,
              CHECK (ended_at >= started_at),
              CHECK ((kind = 'unwatched') = (folder_id IS NOT NULL))
            ) STRICT;
            CREATE INDEX gaps_by_end ON gaps(ended_at);

            -- Checkpoints the hook could not deliver (the agent did not answer), found later in its spool.
            -- By then the command has usually run, so no snapshot is taken: the checkpoint labels the
            -- newest snapshot of the folder at or before the time it was asked for (approximate: later
            -- changes made before the command ran are not in it). gap_id: that time was in a gap.
            CREATE TABLE checkpoint_labels (
              id INTEGER PRIMARY KEY,
              snapshot_id INTEGER NOT NULL REFERENCES snapshots(id) ON DELETE CASCADE,
              label TEXT NOT NULL,
              session_id TEXT,
              requested_at INTEGER NOT NULL,
              approximate INTEGER NOT NULL DEFAULT 1 CHECK (approximate IN (0, 1)),
              gap_id INTEGER REFERENCES gaps(id) ON DELETE SET NULL
            ) STRICT;
            CREATE INDEX checkpoint_labels_by_snapshot ON checkpoint_labels(snapshot_id);

            -- Store copies no entry refers to any more, recorded in the transaction that removed the
            -- entries and deleted by the cleanup job afterwards.
            CREATE TABLE pending_deletions (
              stored_path TEXT PRIMARY KEY NOT NULL,
              queued_at INTEGER NOT NULL
            ) STRICT;
            """)
        try db.execute(sql: "INSERT INTO meta (key, value) VALUES ('created_by_version', ?)",
                       arguments: [UndoKitInfo.version])
    }
}
