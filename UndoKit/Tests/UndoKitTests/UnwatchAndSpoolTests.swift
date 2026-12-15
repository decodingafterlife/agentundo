import Foundation
import GRDB
import Testing
import UndoIPC
@testable import UndoKit
import UndoTestSupport

private struct Fixture {
    let journal: Journal
    let clock: TestWallClock
    let directory: URL
    var listURL: URL { directory.appendingPathComponent("folders.plist") }

    static func make() async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentundo-unwatch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let clock = TestWallClock()
        let journal = try await Journal.open(at: directory.appendingPathComponent("history.sqlite"), clock: clock,
                                             foldersList: directory.appendingPathComponent("folders.plist"))
        return Fixture(journal: journal, clock: clock, directory: directory)
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }

    func current(_ folder: FolderID) async throws -> [String] {
        try await journal.withReader {
            try String.fetchAll($0, sql: "SELECT rel_path FROM entries WHERE folder_id = ? AND superseded_at IS NULL ORDER BY rel_path",
                                arguments: [folder])
        }
    }
}

private extension Journal {
    func allSnapshotCount() async throws -> Int {
        try await withReader { try Int.fetchOne($0, sql: "SELECT count(*) FROM snapshots")! }
    }
}

private func file(_ path: String, _ stored: String) -> EntryDraft {
    EntryDraft(relativePath: path, kind: .file, storedPath: stored)
}

@Suite("Gap kinds", .timeLimit(.minutes(5)))
struct GapKindTests {
    @Test("a start after a recovery records a 'recovered' gap from the restored history's last sign of life")
    func recoveredGap() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        try await fixture.journal.beginRun()
        let lastBeat = fixture.clock.now()
        fixture.clock.advance(by: 3_600)
        let gap = try #require(try await fixture.journal.beginRun(afterRecovery: true))
        #expect(gap.kind == .recovered && gap.startedAt == lastBeat && gap.folderID == nil)
        let notice = GapNotice(gap: gap, restoredSnapshot: nil)
        #expect(notice.message.contains("damaged and restored from a backup"))
    }

    @Test("sleep is not a gap: heartbeats hours apart in one run record nothing")
    func sleepIsNotAGap() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        try await fixture.journal.beginRun()
        try await fixture.journal.heartbeat()
        fixture.clock.advance(by: 10 * 3_600)  // the Mac slept with the agent running
        try await fixture.journal.heartbeat()
        fixture.clock.advance(by: 60)
        try await fixture.journal.heartbeat()
        #expect(try await fixture.journal.gaps().isEmpty)
    }
}

@Suite("Unwatching keeps the history until it expires", .timeLimit(.minutes(5)))
struct UnwatchTests {
    @Test("unwatch supersedes every current entry, leaves the folder list, and reattaching makes them current again")
    func unwatchAndReattach() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let journal = fixture.journal
        let folder = try await journal.addFolder(path: "/Volumes/W/project", caseSensitive: false, rootInode: 42)
        let other = try await journal.addFolder(path: "/Volumes/W/other", caseSensitive: false, rootInode: 43)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline,
                                               entries: [file("a.txt", "s/1/a.txt"), file("b.txt", "s/1/b.txt")]))
        fixture.clock.advance(by: 60)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change, entries: [file("a.txt", "s/2/a.txt")]))
        try await journal.record(SnapshotDraft(folderID: other.id, trigger: .baseline, entries: [file("o.txt", "s/3/o.txt")]))

        fixture.clock.advance(by: 60)
        let unwatchedAt = try await journal.unwatch(folder.id)
        #expect(try await fixture.current(folder.id).isEmpty)
        #expect(try await fixture.current(other.id) == ["o.txt"])
        #expect(try await journal.folders().map(\.id) == [other.id])
        #expect(try FolderList.read(from: fixture.listURL).map(\.uuid) == [other.uuid])
        await #expect(throws: Journal.Problem.unknownFolder(folder.id)) { try await journal.unwatch(folder.id) }

        // Another folder may be watched at the same path meanwhile (a different directory).
        let newcomer = try await journal.addFolder(path: "/Volumes/W/project", caseSensitive: false, rootInode: 99)
        #expect(try await journal.unwatchedFolder(rootInode: 99) == nil)
        try await journal.unwatch(newcomer.id)

        fixture.clock.advance(by: 3_600)
        let found = try #require(try await journal.unwatchedFolder(rootInode: 42))
        #expect(found.id == folder.id && found.unwatchedAt == unwatchedAt)
        let back = try await journal.reattach(folder.id, path: "/Volumes/W/moved", deviceUUID: nil)
        #expect(back.unwatchedAt == nil && back.path == "/Volumes/W/moved" && back.lastEventID == nil)
        #expect(try await fixture.current(folder.id) == ["a.txt", "b.txt"])
        let gaps = try await journal.gaps()
        #expect(gaps.count == 1 && gaps[0].kind == .unwatched && gaps[0].folderID == folder.id)
        #expect(gaps[0].startedAt == unwatchedAt && gaps[0].endedAt == fixture.clock.now())
        // The folder's gap concerns only that folder.
        let inside = unwatchedAt.addingTimeInterval(60)
        #expect(try await journal.gapNotice(at: inside, folder: folder.id)?.gap.kind == .unwatched)
        #expect(try await journal.gapNotice(at: inside, folder: other.id) == nil)
        #expect(try FolderList.read(from: fixture.listURL).map(\.uuid).sorted() == [folder.uuid, other.uuid].sorted())
    }

    @Test("once the retention window has passed, an unwatched folder's history and the folder itself are gone")
    func expires() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let journal = fixture.journal
        let folder = try await journal.addFolder(path: "/Volumes/W/project", caseSensitive: false, rootInode: 42)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline, entries: [file("a.txt", "s/1/a.txt")]))
        try await journal.unwatch(folder.id)
        fixture.clock.advance(by: 6 * 86_400)
        let early = try await journal.prune(tier: .free)
        #expect(early.removedEntries == 0 && early.forgottenFolders.isEmpty)
        #expect(try await journal.unwatchedFolder(rootInode: 42) != nil)

        fixture.clock.advance(by: 2 * 86_400)
        let late = try await journal.prune(tier: .free)
        #expect(late.removedEntries == 1 && late.deletableStoredPaths == ["s/1/a.txt"])
        #expect(late.forgottenFolders == [folder.uuid])
        #expect(try await journal.unwatchedFolder(rootInode: 42) == nil)
        #expect(try await journal.folder(folder.id) == nil)
    }
}

@Suite("Missed-checkpoint spool ingest", .timeLimit(.minutes(5)))
struct SpoolIngestTests {
    @Test("a spool that reached its size limit is ingested, and the alert says checkpoints may have been dropped", .safety("M56"))
    func fullSpoolAlert() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let journal = fixture.journal
        let folder = try await journal.addFolder(path: "/Volumes/W/project", caseSensitive: false)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline, entries: [file("a", "s/0/a")]))
        let spool = MissedCheckpointSpool.self
        var count = 0
        while spool.append(MissedCheckpoint(sessionID: "s", time: fixture.clock.now(), label: "before: step \(count)",
                                            cwd: "/Volumes/W/project"), directory: fixture.directory) == .appended {
            count += 1
        }
        #expect(spool.append(MissedCheckpoint(sessionID: "s", time: fixture.clock.now(), label: "dropped"),
                             directory: fixture.directory) == .full)
        fixture.clock.advance(by: 1)
        let result = try await journal.ingestMissedCheckpoints(from: fixture.directory)
        #expect(result.spoolWasFull && result.recorded == count)
        let alert = try #require(try await journal.activeAlerts().first { $0.kind == AlertKind.missedCheckpoints.rawValue })
        #expect(alert.details["spool_was_full"] as? Bool == true, "\(alert.details)")
        // Emptied: the next hook can write again.
        #expect(spool.append(MissedCheckpoint(sessionID: "s", time: fixture.clock.now(), label: "next"),
                             directory: fixture.directory) == .appended)
    }

    @Test("a missed checkpoint labels the newest snapshot at or before its time, takes no snapshot, and skips duplicates and bad lines", .safety("M55", "R6"))
    func ingest() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let journal = fixture.journal
        let folder = try await journal.addFolder(path: "/Volumes/W/project", caseSensitive: false)
        let other = try await journal.addFolder(path: "/Volumes/W/other", caseSensitive: false)
        try await journal.record(SnapshotDraft(folderID: other.id, trigger: .baseline, entries: [file("o", "s/0/o")]))
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline, entries: [file("dist/a", "s/1/dist/a")]))
        let asked = fixture.clock.now()
        // The agent answered after the hook's deadline: this one is recorded already, in session s1.
        fixture.clock.advance(by: 0.3)
        let checkpoint = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .checkpoint,
                                                                label: "Bash: make", sessionID: "s1", entries: []))
        let spool = MissedCheckpointSpool.self
        #expect(spool.append(MissedCheckpoint(sessionID: "s1", time: asked, label: "Bash: make"), directory: fixture.directory) == .appended)
        #expect(spool.append(MissedCheckpoint(sessionID: "s1", time: asked.addingTimeInterval(5), label: "Bash: rm -rf dist"),
                             directory: fixture.directory) == .appended)
        let handle = try FileHandle(forWritingTo: fixture.directory.appendingPathComponent(spool.fileName))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("not json\n".utf8))
        try handle.close()
        // The command ran before the spool was read: dist is gone in a later snapshot.
        fixture.clock.advance(by: 30)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change,
                                               entries: [EntryDraft(relativePath: "dist/a", kind: .deleted)]))
        let snapshotsBefore = try await journal.allSnapshotCount()

        fixture.clock.advance(by: 60)
        let result = try await journal.ingestMissedCheckpoints(from: fixture.directory)
        #expect(result == SpoolIngest(recorded: 1, labels: 1, alreadyRecorded: 1, malformed: 1))
        #expect(try await journal.allSnapshotCount() == snapshotsBefore)
        // Only the session's folder, on the snapshot from before the command (the checkpoint).
        let labels = try await journal.checkpointLabels(on: [checkpoint.id])
        #expect(labels.count == 1 && labels[0].label == "Bash: rm -rf dist" && labels[0].approximate && labels[0].gapID == nil)
        #expect(abs(labels[0].requestedAt.timeIntervalSince(asked.addingTimeInterval(5))) < 0.001)
        #expect(try await journal.activeAlerts().map(\.kind) == [AlertKind.missedCheckpoints.rawValue])
        let left = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
        #expect(!left.contains { $0.hasPrefix("missed-checkpoints") })
        #expect(try await journal.ingestMissedCheckpoints(from: fixture.directory) == SpoolIngest())
    }

    @Test("with two watched folders, the label goes on the one containing cwd; without a usable cwd the earlier rule applies")
    func placedByWorkingDirectory() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let journal = fixture.journal
        // Real directories, so a cwd given through a symlink can be resolved.
        let real = try #require(resolvedPath(fixture.directory.path))
        for name in ["app", "lib", "app/src", "other"] {
            try FileManager.default.createDirectory(atPath: real + "/" + name, withIntermediateDirectories: false)
        }
        #expect(symlink(real + "/lib", real + "/lib-link") == 0)
        let app = try await journal.addFolder(path: real + "/app", caseSensitive: false)
        let lib = try await journal.addFolder(path: real + "/lib", caseSensitive: false)
        let appBase = try await journal.record(SnapshotDraft(folderID: app.id, trigger: .baseline, entries: [file("a", "s/1/a")]))
        let libBase = try await journal.record(SnapshotDraft(folderID: lib.id, trigger: .baseline, entries: [file("l", "s/2/l")]))
        // Session "s" has a recorded checkpoint in app only.
        fixture.clock.advance(by: 1)
        let appCheckpoint = try await journal.record(SnapshotDraft(folderID: app.id, trigger: .checkpoint, label: "Bash: ls",
                                                                   sessionID: "s", entries: []))
        fixture.clock.advance(by: 120)
        let asked = fixture.clock.now()
        let spool = MissedCheckpointSpool.self
        for (label, cwd) in [("in lib", real + "/lib"), ("in app/src, other case", real + "/APP/src"),
                             ("through a symlink", real + "/lib-link"), ("outside", real + "/other"),
                             ("no cwd", nil as String?)] {
            #expect(spool.append(MissedCheckpoint(sessionID: "s", time: asked, label: label, cwd: cwd),
                                 directory: fixture.directory) == .appended)
        }
        fixture.clock.advance(by: 60)
        let result = try await journal.ingestMissedCheckpoints(from: fixture.directory)
        #expect(result.recorded == 5 && result.labels == 5)
        let onApp = try await journal.checkpointLabels(on: [appBase.id, appCheckpoint.id]).map(\.label)
        let onLib = try await journal.checkpointLabels(on: [libBase.id]).map(\.label)
        #expect(Set(onLib) == ["in lib", "through a symlink"])
        // Inside app, and the fallback (the session's folder) for a cwd outside both or none.
        #expect(Set(onApp) == ["in app/src, other case", "outside", "no cwd"])
        #expect(try await journal.checkpointLabels(on: [appCheckpoint.id]).count == 3)  // the newest snapshot before the time
    }

    @Test("without a known session every watched folder is labelled; a time in a gap links it; a time before anything is unplaced")
    func gapsAndFolders() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let journal = fixture.journal
        let first = try await journal.addFolder(path: "/Volumes/W/one", caseSensitive: false)
        let second = try await journal.addFolder(path: "/Volumes/W/two", caseSensitive: false)
        let tooEarly = fixture.clock.now()
        fixture.clock.advance(by: 1)
        try await journal.beginRun()
        let one = try await journal.record(SnapshotDraft(folderID: first.id, trigger: .baseline, entries: [file("a", "s/1/a")]))
        let two = try await journal.record(SnapshotDraft(folderID: second.id, trigger: .baseline, entries: [file("b", "s/2/b")]))
        try await journal.heartbeat()
        fixture.clock.advance(by: 600)  // the agent was not running: the hook spooled meanwhile
        let asked = fixture.clock.now()
        fixture.clock.advance(by: 600)
        let gap = try #require(try await journal.beginRun())
        let spool = MissedCheckpointSpool.self
        #expect(spool.append(MissedCheckpoint(sessionID: "new", time: asked, label: "Bash: rm x"), directory: fixture.directory) == .appended)
        #expect(spool.append(MissedCheckpoint(sessionID: "new", time: tooEarly, label: "early"), directory: fixture.directory) == .appended)

        let result = try await journal.ingestMissedCheckpoints(from: fixture.directory)
        #expect(result.recorded == 1 && result.labels == 2 && result.inGap == 1 && result.unplaced == 1)
        let labels = try await journal.checkpointLabels(on: [one.id, two.id])
        #expect(Set(labels.map(\.snapshotID)) == [one.id, two.id])
        #expect(labels.allSatisfy { $0.gapID == gap.id && $0.label == "Bash: rm x" })
    }

    @Test("a file whose lines were recorded before the agent stopped is deleted, not recorded twice", .safety("M55"))
    func leftoverAlreadyIngested() async throws {
        let fixture = try await Fixture.make()
        defer { fixture.remove() }
        let journal = fixture.journal
        let folder = try await journal.addFolder(path: "/Volumes/W/project", caseSensitive: false)
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline, entries: [file("a", "s/1/a")]))
        fixture.clock.advance(by: 1)
        let name = "missed-checkpoints.\(UUID().uuidString).ingesting"
        let line = MissedCheckpointSpool.encode(MissedCheckpoint(sessionID: "s", time: fixture.clock.now(), label: "x"))
        try line.write(to: fixture.directory.appendingPathComponent(name))
        // As if the transaction committed and the agent stopped before deleting the file.
        try await journal.withWriter {
            try $0.execute(sql: "INSERT INTO meta (key, value) VALUES (?, '1')", arguments: ["spool.ingested." + name])
        }
        #expect(try await journal.ingestMissedCheckpoints(from: fixture.directory) == SpoolIngest())
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.appendingPathComponent(name).path))

        // A leftover that was not recorded is recorded.
        try line.write(to: fixture.directory.appendingPathComponent("missed-checkpoints.\(UUID().uuidString).ingesting"))
        #expect(try await journal.ingestMissedCheckpoints(from: fixture.directory).recorded == 1)
    }
}

/// `realpath(3)`, outside test macros: Swift 6.2 and 6.3 cannot expand a multi-statement closure
/// with `$0` inside `#require`.
private func resolvedPath(_ path: String) -> String? {
    guard let real = realpath(path, nil) else { return nil }
    defer { free(real) }
    return String(cString: real)
}
