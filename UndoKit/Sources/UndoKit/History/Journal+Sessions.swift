import Foundation
import GRDB

/// One hook event of an agent session, as the agent learned of it: answered, or later from the
/// missed-checkpoint spool.
public struct SessionEvent: Sendable, Equatable {
    public var sessionID: String
    public var agent: String
    /// For an answered event, when its checkpoints were recorded (the agent's clock, like snapshot
    /// times: changes recorded before it belong to the time before the event); for a missed one,
    /// when the hook ran.
    public var time: Date
    public var cwd: String?
    /// The folder holding the session's transcript. Only its name and the names and dates of files
    /// in it are ever looked at, never their contents.
    public var transcriptDirectory: String?
    public var promptID: String?
    /// A session start's source (startup, resume, clear, compact, fork).
    public var startSource: String?
    /// The end of a turn (Stop).
    public var endsTurn = false
    /// Recorded from the spool: the agent did not answer the hook in time.
    public var missed = false

    public init(sessionID: String, agent: String, time: Date, cwd: String? = nil, transcriptDirectory: String? = nil,
                promptID: String? = nil, startSource: String? = nil, endsTurn: Bool = false, missed: Bool = false) {
        self.sessionID = sessionID
        self.agent = agent
        self.time = time
        self.cwd = cwd
        self.transcriptDirectory = transcriptDirectory
        self.promptID = promptID
        self.startSource = startSource
        self.endsTurn = endsTurn
        self.missed = missed
    }
}

/// An agent session and what it did, grouped from the history.
public struct AgentSession: Sendable, Equatable {
    public var sessionID: String
    public var agent: String
    public var firstEventAt: Date
    public var lastEventAt: Date
    public var cwd: String?
    public var transcriptDirectory: String?
    public var hookEvents: Int
    public var missedEvents: Int
    public var lastPromptID: String?
    public var startSource: String?
    public var stoppedAt: Date?
    /// Its checkpoints: recorded ones and missed ones placed as labels.
    public var checkpoints: Int
    /// The folders its checkpoints are in.
    public var folders: [FolderID]
    /// Paths recorded as changed in those folders between its first and last hook event. Changes
    /// made meanwhile by anything else in those folders are counted too: the history cannot tell
    /// who made a change.
    public var changedPaths: Int
}

extension AgentSession: FetchableRecord {
    public init(row: Row) throws {
        sessionID = row["session_id"]
        agent = row["agent"]
        firstEventAt = DatabaseTime.date(row["first_event_at"])
        lastEventAt = DatabaseTime.date(row["last_event_at"])
        cwd = row["cwd"]
        transcriptDirectory = row["transcript_dir"]
        hookEvents = row["hook_events"]
        missedEvents = row["missed_events"]
        lastPromptID = row["last_prompt_id"]
        startSource = row["start_source"]
        stoppedAt = (row["stopped_at"] as Int64?).map(DatabaseTime.date)
        checkpoints = 0
        folders = []
        changedPaths = 0
    }
}

extension Journal {
    /// Counts a hook event in its session's row, creating the row for a new session.
    public func noteSessionEvent(_ event: SessionEvent) async throws {
        try await pool.write { try Self.noteSessionEvent(event, db: $0) }
    }

    /// The same inside a transaction (the spool ingest notes its lines with their labels). Events
    /// may arrive out of order (missed ones later): the times widen, and the newest event's cwd,
    /// transcript folder, prompt and start source are kept.
    static func noteSessionEvent(_ event: SessionEvent, db: Database) throws {
        let time = DatabaseTime.nanoseconds(event.time)
        try db.execute(sql: """
            INSERT INTO sessions (session_id, agent, first_event_at, last_event_at, cwd, transcript_dir, hook_events,
              missed_events, last_prompt_id, start_source, stopped_at)
            VALUES (?1, ?2, ?3, ?3, ?4, ?5, 1, ?6, ?7, ?8, ?9)
            ON CONFLICT (session_id) DO UPDATE SET
              first_event_at = min(first_event_at, excluded.first_event_at),
              last_event_at = max(last_event_at, excluded.last_event_at),
              cwd = CASE WHEN excluded.last_event_at >= last_event_at THEN coalesce(excluded.cwd, cwd) ELSE cwd END,
              transcript_dir = CASE WHEN excluded.last_event_at >= last_event_at
                THEN coalesce(excluded.transcript_dir, transcript_dir) ELSE transcript_dir END,
              last_prompt_id = CASE WHEN excluded.last_event_at >= last_event_at
                THEN coalesce(excluded.last_prompt_id, last_prompt_id) ELSE last_prompt_id END,
              start_source = CASE WHEN excluded.last_event_at >= last_event_at
                THEN coalesce(excluded.start_source, start_source) ELSE start_source END,
              hook_events = hook_events + 1,
              missed_events = missed_events + excluded.missed_events,
              stopped_at = CASE WHEN excluded.stopped_at IS NULL THEN stopped_at
                ELSE max(coalesce(stopped_at, excluded.stopped_at), excluded.stopped_at) END
            """, arguments: [event.sessionID, event.agent, time, event.cwd, event.transcriptDirectory,
                             event.missed ? 1 : 0, event.promptID, event.startSource, event.endsTurn ? time : nil])
    }

    /// The sessions with the newest hook events first, each with its checkpoints, folders and the
    /// number of paths changed in those folders between its first and last event.
    public func sessions(limit: Int) async throws -> [AgentSession] {
        try await pool.read { db in
            var sessions = try AgentSession.fetchAll(db, sql: """
                SELECT * FROM sessions ORDER BY last_event_at DESC, session_id LIMIT ?
                """, arguments: [max(0, limit)])
            for index in sessions.indices {
                let id = sessions[index].sessionID
                let recorded = try Int.fetchOne(db, sql: """
                    SELECT count(*) FROM snapshots WHERE session_id = ? AND trigger = 'checkpoint'
                    """, arguments: [id]) ?? 0
                let missed = try Int.fetchOne(db, sql: """
                    SELECT count(DISTINCT requested_at) FROM checkpoint_labels WHERE session_id = ?
                    """, arguments: [id]) ?? 0
                let folders = try FolderID.fetchAll(db, sql: """
                    SELECT folder_id FROM snapshots WHERE session_id = ? AND folder_id IS NOT NULL
                    UNION
                    SELECT snapshots.folder_id FROM checkpoint_labels JOIN snapshots ON snapshots.id = checkpoint_labels.snapshot_id
                    WHERE checkpoint_labels.session_id = ? AND snapshots.folder_id IS NOT NULL
                    ORDER BY 1
                    """, arguments: [id, id])
                var changed = 0
                let first = DatabaseTime.nanoseconds(sessions[index].firstEventAt)
                let last = DatabaseTime.nanoseconds(sessions[index].lastEventAt)
                for folder in folders {
                    changed += try Int.fetchOne(db, sql: """
                        SELECT count(DISTINCT entries.path_key) FROM snapshots JOIN entries ON entries.snapshot_id = snapshots.id
                        WHERE snapshots.folder_id = ? AND snapshots.created_at BETWEEN ? AND ?
                          AND snapshots.trigger NOT IN ('baseline', 'restore')
                        """, arguments: [folder, first, last]) ?? 0
                }
                sessions[index].checkpoints = recorded + missed
                sessions[index].folders = folders
                sessions[index].changedPaths = changed
            }
            return sessions
        }
    }
}
