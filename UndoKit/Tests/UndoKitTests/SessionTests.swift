import Foundation
import Testing
import UndoIPC
@testable import UndoKit
import UndoTestSupport

/// A journal in its own temporary directory, with a test clock.
private struct SessionFixture {
    let directory: URL
    let clock = TestWallClock()
    let journal: Journal

    init() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("agentundo-sessions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        journal = try await Journal.open(at: directory.appendingPathComponent("history.sqlite"), clock: clock)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func change(_ folder: FolderID, _ paths: [String], session: String? = nil) async throws {
        var draft = SnapshotDraft(folderID: folder, trigger: .change,
                                  entries: paths.map { EntryDraft(relativePath: $0, kind: .file, storedPath: "c/\(UUID().uuidString)") })
        draft.sessionID = session
        _ = try await journal.record(draft)
    }

    func checkpoint(_ folder: FolderID, session: String, prompt: String?) async throws -> Snapshot {
        var draft = SnapshotDraft(folderID: folder, trigger: .checkpoint, label: "before: x", sessionID: session,
                                  agent: "claude-code", entries: [])
        draft.promptID = prompt
        return try await journal.record(draft)
    }
}

@Suite("Agent sessions", .timeLimit(.minutes(5)))
struct SessionTests {
    @Test("a session groups its checkpoints, folders and the paths changed between its first and last hook event; the baseline and changes before or after are not its own")
    func grouping() async throws {
        let fixture = try await SessionFixture()
        defer { fixture.remove() }
        let journal = fixture.journal, clock = fixture.clock
        let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: false)
        let other = try await journal.addFolder(path: "/tmp/other", caseSensitive: false)
        _ = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline,
                                                   entries: [EntryDraft(relativePath: "a", kind: .file, storedPath: "c/a")]))
        clock.advance(by: 10)
        try await fixture.change(folder.id, ["before.txt"])
        clock.advance(by: 10)

        let start = try await fixture.checkpoint(folder.id, session: "s1", prompt: "p1")
        try await journal.noteSessionEvent(SessionEvent(sessionID: "s1", agent: "claude-code", time: clock.now(),
                                                        cwd: "/tmp/project", transcriptDirectory: "/t/-tmp-project",
                                                        promptID: "p1", startSource: "startup"))
        clock.advance(by: 1)
        try await fixture.change(folder.id, ["src/a.swift", "src/b.swift"])
        try await fixture.change(other.id, ["elsewhere.txt"])  // not a folder of this session
        clock.advance(by: 1)
        try await fixture.change(folder.id, ["src/a.swift"])  // the same path again: one path
        _ = try await fixture.checkpoint(folder.id, session: "s1", prompt: "p2")
        try await journal.noteSessionEvent(SessionEvent(sessionID: "s1", agent: "claude-code", time: clock.now(),
                                                        cwd: "/tmp/project", promptID: "p2"))
        try await journal.noteSessionEvent(SessionEvent(sessionID: "s1", agent: "claude-code", time: clock.now() - 0.5,
                                                        cwd: "/tmp/project", missed: true))
        clock.advance(by: 1)
        try await journal.noteSessionEvent(SessionEvent(sessionID: "s1", agent: "claude-code", time: clock.now(),
                                                        promptID: "p2", endsTurn: true))
        clock.advance(by: 10)
        try await fixture.change(folder.id, ["after.txt"])

        let sessions = try await journal.sessions(limit: 10)
        let session = try #require(sessions.first)
        #expect(sessions.count == 1)
        #expect(session.hookEvents == 4 && session.missedEvents == 1 && session.checkpoints == 2)
        #expect(session.folders == [folder.id] && session.changedPaths == 2, "\(session)")
        #expect(session.startSource == "startup" && session.lastPromptID == "p2" && session.cwd == "/tmp/project")
        #expect(session.transcriptDirectory == "/t/-tmp-project" && session.stoppedAt == session.lastEventAt)
        #expect(try await journal.snapshot(start.id)?.promptID == "p1")
    }

    @Test("events out of order (missed ones arrive later) widen the times and keep the newest event's details; newest session first")
    func outOfOrder() async throws {
        let fixture = try await SessionFixture()
        defer { fixture.remove() }
        let journal = fixture.journal
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        try await journal.noteSessionEvent(SessionEvent(sessionID: "s", agent: "claude-code", time: t0 + 100, cwd: "/new",
                                                        promptID: "p-new", startSource: "resume"))
        try await journal.noteSessionEvent(SessionEvent(sessionID: "s", agent: "claude-code", time: t0 + 50, cwd: "/old",
                                                        promptID: "p-old", startSource: "startup", endsTurn: true, missed: true))
        try await journal.noteSessionEvent(SessionEvent(sessionID: "s", agent: "claude-code", time: t0 + 200))
        try await journal.noteSessionEvent(SessionEvent(sessionID: "earlier", agent: "claude-code", time: t0 + 150))
        let sessions = try await journal.sessions(limit: 10)
        #expect(sessions.map(\.sessionID) == ["s", "earlier"])
        let session = sessions[0]
        #expect(session.firstEventAt == t0 + 50 && session.lastEventAt == t0 + 200)
        #expect(session.cwd == "/new" && session.lastPromptID == "p-new" && session.startSource == "resume")
        #expect(session.stoppedAt == t0 + 50 && session.hookEvents == 3 && session.missedEvents == 1)
        #expect(try await journal.sessions(limit: 1).map(\.sessionID) == ["s"])
    }

    @Test("a missed checkpoint from the spool counts as a missed hook event in its session; a line the agent did record is not counted twice")
    func spoolCounts() async throws {
        let fixture = try await SessionFixture()
        defer { fixture.remove() }
        let journal = fixture.journal, clock = fixture.clock
        let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: false)
        let recorded = try await fixture.checkpoint(folder.id, session: "s", prompt: nil)
        try await journal.noteSessionEvent(SessionEvent(sessionID: "s", agent: "claude-code", time: clock.now()))
        let label = try #require(try await journal.snapshot(recorded.id)?.label)
        clock.advance(by: 5)
        let spool = fixture.directory.appendingPathComponent("spool")
        #expect(MissedCheckpointSpool.append(MissedCheckpoint(sessionID: "s", time: recorded.createdAt, label: label,
                                                              cwd: "/tmp/project"), directory: spool) == .appended)
        #expect(MissedCheckpointSpool.append(MissedCheckpoint(sessionID: "s", time: clock.now(), label: "before: rm x",
                                                              cwd: "/tmp/project"), directory: spool) == .appended)
        let ingest = try await journal.ingestMissedCheckpoints(from: spool)
        #expect(ingest.alreadyRecorded == 1 && ingest.recorded == 1)
        let session = try #require(try await journal.sessions(limit: 1).first)
        #expect(session.hookEvents == 2 && session.missedEvents == 1 && session.checkpoints == 2)
        #expect(session.lastEventAt == clock.now())
    }

    @Test("cleanup forgets a session whose last event is past the window and none of whose snapshots is left")
    func pruned() async throws {
        let fixture = try await SessionFixture()
        defer { fixture.remove() }
        let journal = fixture.journal, clock = fixture.clock
        let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: false)
        for id in ["gone", "kept-by-snapshot"] {
            try await journal.noteSessionEvent(SessionEvent(sessionID: id, agent: "claude-code", time: clock.now(), cwd: "/p"))
        }
        _ = try await fixture.checkpoint(folder.id, session: "gone", prompt: nil)  // empty: pruned with its time
        try await fixture.change(folder.id, ["kept.txt"], session: "kept-by-snapshot")  // its file's current version
        clock.advance(by: 40 * 86_400)
        try await journal.noteSessionEvent(SessionEvent(sessionID: "recent", agent: "claude-code", time: clock.now()))
        _ = try await journal.prune(tier: .pro)
        #expect(Set(try await journal.sessions(limit: 10).map(\.sessionID)) == ["kept-by-snapshot", "recent"])
    }
}
