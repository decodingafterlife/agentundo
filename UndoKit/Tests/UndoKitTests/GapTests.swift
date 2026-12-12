import Foundation
import Testing
@testable import UndoKit
import UndoTestSupport

private func makeJournal() async throws -> (Journal, TestWallClock, URL) {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("agentundo-gaps-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let clock = TestWallClock()
    return (try await Journal.open(at: directory.appendingPathComponent("history.sqlite"), clock: clock), clock, directory)
}

@Suite("Gaps while the agent is not running", .timeLimit(.minutes(5)))
struct GapTests {
    @Test("the first start records no gap")
    func firstStart() async throws {
        let (journal, _, directory) = try await makeJournal()
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(try await journal.beginRun() == nil)
        #expect(try await journal.gaps().isEmpty)
    }

    @Test("after a clean stop, the gap runs from the stop to the next start", .safety("M21"))
    func cleanStop() async throws {
        let (journal, clock, directory) = try await makeJournal()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await journal.beginRun()
        clock.advance(by: 600)
        try await journal.heartbeat()
        clock.advance(by: 30)
        let stoppedAt = clock.now()
        try await journal.endRun()
        clock.advance(by: 3_600)
        let gap = try #require(try await journal.beginRun())
        #expect(gap.kind == .stopped && gap.startedAt == stoppedAt && gap.endedAt == clock.now())
        // The next start after a crash is not taken for a clean stop again.
        clock.advance(by: 120)
        #expect(try await journal.beginRun()?.kind == .crashed)
    }

    @Test("after a crash, the gap runs from the last heartbeat", .safety("M21"))
    func crash() async throws {
        let (journal, clock, directory) = try await makeJournal()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await journal.beginRun()
        clock.advance(by: 60)
        let lastBeat = clock.now()
        try await journal.heartbeat()
        clock.advance(by: 45)  // killed here, before the next heartbeat
        clock.advance(by: 900)
        let gap = try #require(try await journal.beginRun())
        #expect(gap.kind == .crashed && gap.startedAt == lastBeat)
        #expect(try await journal.gaps() == [gap])
    }

    @Test("a restore to a time in a gap warns, and names the state it restores: the last one before the gap", .safety("M22"))
    func restoreNotice() async throws {
        let (journal, clock, directory) = try await makeJournal()
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = try await journal.addFolder(path: "/Volumes/Work/project", caseSensitive: false)
        try await journal.beginRun()
        let before = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline, entries: [
            EntryDraft(relativePath: "a.txt", kind: .file, storedPath: "x/y/a.txt"),
        ]))
        clock.advance(by: 60)
        try await journal.endRun()
        let stoppedAt = clock.now()
        clock.advance(by: 7_200)
        try await journal.beginRun()
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .rescan, entries: [
            EntryDraft(relativePath: "a.txt", kind: .deleted),
        ]))

        let inside = stoppedAt.addingTimeInterval(3_600)
        let notice = try #require(try await journal.gapNotice(at: inside, folder: folder.id))
        #expect(notice.gap.kind == .stopped && notice.restoredSnapshot == before)
        #expect(notice.message.contains("was not running") && notice.message.contains("brings back the folder as last recorded"))
        #expect(try await journal.gapNotice(at: stoppedAt.addingTimeInterval(-30), folder: folder.id) == nil)
        #expect(try await journal.gapNotice(at: clock.now().addingTimeInterval(10), folder: folder.id) == nil)
    }

    @Test("the saved event ID is written with the snapshot, in the same transaction")
    func eventIDWithSnapshot() async throws {
        let (journal, _, directory) = try await makeJournal()
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = try await journal.addFolder(path: "/Volumes/Work/project", caseSensitive: false,
                                                 deviceUUID: "VOL", rootInode: 77)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change, entries: [
            EntryDraft(relativePath: "a.txt", kind: .file, storedPath: "x/y/a.txt"),
        ], lastEventID: 123_456))
        let saved = try #require(try await journal.folder(folder.id))
        #expect(saved.lastEventID == 123_456 && saved.deviceUUID == "VOL" && saved.rootInode == 77)
        try await journal.setEventState(folder: folder.id, lastEventID: nil, deviceUUID: nil)
        let cleared = try #require(try await journal.folder(folder.id))
        #expect(cleared.lastEventID == nil && cleared.deviceUUID == nil)
    }
}
