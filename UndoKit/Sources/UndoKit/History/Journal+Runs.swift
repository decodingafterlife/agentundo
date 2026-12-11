import Foundation
import GRDB
import os

private let historyRunLog = Logger(subsystem: "io.github.decodingafterlife.undokit", category: "runs")

/// When the agent runs, and the gaps between its runs.
///
/// The agent calls `beginRun` at start, `heartbeat` about once a minute and `endRun` when it stops
/// cleanly. The time from the last sign of life to the next start is a gap: changes made then are
/// found only afterwards (by replaying FSEvents or rescanning), recorded at that later time, and
/// their intermediate versions are lost. A restore to a time inside a gap must say so.
extension Journal {
    private enum RunKey {
        /// Last time the agent was known to be running (nanoseconds).
        static let lastAlive = "run.last_alive"
        /// Set by a clean stop, cleared by the next start.
        static let cleanStop = "run.clean_stop"
    }

    /// Starts a run. If an earlier run left a sign of life, records the time since then as a gap
    /// and returns it (`stopped` after a clean stop, `crashed` otherwise). `afterRecovery`: the
    /// history was just restored from a backup, so the gap (from the backup's last sign of life)
    /// is `recovered`: what was recorded in it is lost.
    ///
    /// Only the start of an agent process (or a recovery) calls this: a Mac that sleeps with the agent
    /// running has no gap, since the same process keeps watching (FSEvents catches up at wake).
    @discardableResult
    public func beginRun(afterRecovery: Bool = false) async throws -> Gap? {
        let now = DatabaseTime.nanoseconds(clock.now())
        return try await withWriter { db in
            func value(_ key: String) throws -> Int64? {
                try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [key]).flatMap { Int64($0) }
            }
            let cleanStop = try value(RunKey.cleanStop)
            let start = try cleanStop ?? value(RunKey.lastAlive)
            var gap: Gap?
            if let start {
                let kind: Gap.Kind = afterRecovery ? .recovered : cleanStop != nil ? .stopped : .crashed
                let startedAt = min(start, now)  // a clock that went backwards leaves an empty gap
                try db.execute(sql: "INSERT INTO gaps (started_at, ended_at, kind) VALUES (?, ?, ?)",
                               arguments: [startedAt, now, kind.rawValue])
                gap = Gap(id: db.lastInsertedRowID, startedAt: DatabaseTime.date(startedAt),
                          endedAt: DatabaseTime.date(now), kind: kind)
            }
            try db.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [RunKey.cleanStop])
            try Self.setMeta(RunKey.lastAlive, now, db)
            return gap
        }
    }

    /// Records that the agent is still running. Call about once a minute: a crash gap starts at the
    /// last heartbeat, so it may begin up to that long before the crash (it errs on the safe side).
    public func heartbeat() async throws {
        let now = DatabaseTime.nanoseconds(clock.now())
        try await withWriter { try Self.setMeta(RunKey.lastAlive, now, $0) }
    }

    /// Records a clean stop: the next start records a gap from now.
    public func endRun() async throws {
        let now = DatabaseTime.nanoseconds(clock.now())
        try await withWriter { db in
            try Self.setMeta(RunKey.lastAlive, now, db)
            try Self.setMeta(RunKey.cleanStop, now, db)
        }
    }

    /// Writes a heartbeat every `interval` until the task is cancelled. Errors are retried at the next
    /// beat: a missed heartbeat only makes a later crash gap start earlier.
    public func keepAlive(every interval: Duration = .seconds(60)) async {
        while !Task.isCancelled {
            do {
                try await heartbeat()
            } catch {
                // A missed heartbeat only makes a later crash gap start earlier; keep trying.
                historyRunLog.error("Heartbeat failed: \(String(describing: error), privacy: .public)")
            }
            do { try await Task.sleep(for: interval) } catch { return }  // cancelled
        }
    }

    /// Every recorded gap (the agent's and every folder's), oldest first.
    public func gaps() async throws -> [Gap] {
        try await withReader { try Gap.fetchAll($0, sql: "SELECT * FROM gaps ORDER BY started_at, id") }
    }

    /// The gap containing `date`, if the agent was not running then (or, with `folder`, that folder
    /// was not watched).
    public func gap(containing date: Date, folder: FolderID? = nil) async throws -> Gap? {
        let time = DatabaseTime.nanoseconds(date)
        return try await withReader {
            try Gap.fetchOne($0, sql: """
                SELECT * FROM gaps WHERE ended_at >= ? AND started_at <= ? AND (folder_id IS NULL OR folder_id = ?)
                ORDER BY ended_at LIMIT 1
                """, arguments: [time, time, folder])
        }
    }

    /// What a restore of `folder` to `date` must warn about when AgentUndo was not running then: the
    /// gap, and the state that would be restored (the newest snapshot at or before `date`, taken
    /// before the gap began). Nil when `date` is outside every gap.
    public func gapNotice(at date: Date, folder: FolderID) async throws -> GapNotice? {
        guard let gap = try await gap(containing: date, folder: folder) else { return nil }
        return GapNotice(gap: gap, restoredSnapshot: try await snapshot(at: date, folder: folder))
    }

    private static func setMeta(_ key: String, _ value: Int64, _ db: Database) throws {
        try db.execute(sql: "INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                       arguments: [key, String(value)])
    }
}

/// A warning for a restore to a time when the agent was not running.
public struct GapNotice: Sendable, Equatable {
    public var gap: Gap
    /// The snapshot the restore would bring back: the folder as last recorded before `gap` began.
    /// Nil if nothing was recorded before then.
    public var restoredSnapshot: Snapshot?

    /// The text shown before restoring, for example by `agentundo restore --at`.
    public var message: String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let why = switch gap.kind {
        case .crashed: "was not running (it stopped unexpectedly)"
        case .stopped: "was not running"
        case .recovered: "lost what it recorded (its history was damaged and restored from a backup)"
        case .unwatched: "was not watching this folder"
        }
        let state = restoredSnapshot.map { "the folder as last recorded at \(formatter.string(from: $0.createdAt))" }
            ?? "nothing: no state was recorded before then"
        return """
            AgentUndo \(why) from \(formatter.string(from: gap.startedAt)) to \(formatter.string(from: gap.endedAt)). \
            Changes made in that time were recorded only when it started again, without their \
            intermediate versions. This restore brings back \(state).
            """
    }
}
