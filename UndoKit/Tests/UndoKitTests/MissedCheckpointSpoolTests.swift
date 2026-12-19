import Darwin
import Foundation
import Testing
import UndoTestSupport
import UndoIPC

/// A fresh temporary spool directory per test (rule 8: never a real user folder).
private struct TempDir: ~Copyable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("spool-tests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("AgentUndo", isDirectory: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    var spoolFile: URL { url.appendingPathComponent(MissedCheckpointSpool.fileName) }
}

private func lines(of file: URL) throws -> [Data] {
    try Data(contentsOf: file).split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        .dropLast()  // the file ends with "\n"
        .map { Data($0) }
}

private func mode(of path: URL) -> mode_t {
    var info = stat()
    #expect(lstat(path.path, &info) == 0)
    return info.st_mode & 0o777
}

@Suite("Missed-checkpoint spool", .timeLimit(.minutes(5)))
struct MissedCheckpointSpoolTests {
    private let time = Date(timeIntervalSince1970: 1_796_000_000.25)  // exact in binary and in milliseconds

    @Test("a record is one JSON line under 512 bytes that round-trips")
    func recordRoundTrips() throws {
        let record = MissedCheckpoint(sessionID: "abc-123", time: time, label: "before: rm -rf dist")
        let data = MissedCheckpointSpool.encode(record)
        #expect(data.count <= MissedCheckpointSpool.maxRecordBytes)
        #expect(data.last == UInt8(ascii: "\n"))
        #expect(data.dropLast().contains(UInt8(ascii: "\n")) == false)
        let decoded = try MissedCheckpointSpool.decode(Data(data.dropLast()))
        #expect(decoded == record)
    }

    @Test("long and multibyte fields are truncated to fit 512 bytes and stay valid", .safety("M53"))
    func longFieldsAreTruncated() throws {
        let label = "before: " + String(repeating: "rm -rf 📁/ünïcödé ", count: 200)
        let session = String(repeating: "s", count: 1_000)
        let data = MissedCheckpointSpool.encode(MissedCheckpoint(sessionID: session, time: time, label: label))
        #expect(data.count <= MissedCheckpointSpool.maxRecordBytes)
        let decoded = try MissedCheckpointSpool.decode(Data(data.dropLast()))
        #expect(label.hasPrefix(decoded.label))
        #expect(session.hasPrefix(decoded.sessionID))
        #expect(!decoded.label.isEmpty)
        #expect(decoded.time == time)
    }

    @Test("cwd: kept when absolute; with a long label the label is shortened first; a cwd too long to fit is dropped, never cut", .safety("M53"))
    func workingDirectory() throws {
        func roundTrip(_ record: MissedCheckpoint) throws -> MissedCheckpoint {
            let data = MissedCheckpointSpool.encode(record)
            #expect(data.count <= MissedCheckpointSpool.maxRecordBytes)
            return try MissedCheckpointSpool.decode(Data(data.dropLast()))
        }
        let cwd = "/Users/me/code/project/sub dir/ünï"
        #expect(try roundTrip(MissedCheckpoint(sessionID: "s", time: time, label: "before: make", cwd: cwd))
            == MissedCheckpoint(sessionID: "s", time: time, label: "before: make", cwd: cwd))
        // Older records (and hooks) have no cwd.
        #expect(try MissedCheckpointSpool.decode(Data(#"{"label":"x","session_id":"s","time":"2026-12-10T10:00:00Z"}"#.utf8)).cwd == nil)
        #expect(try roundTrip(MissedCheckpoint(sessionID: "s", time: time, label: "x", cwd: "relative/dir")).cwd == nil)

        let longLabel = "before: " + String(repeating: "rm -rf build ", count: 60)
        let kept = try roundTrip(MissedCheckpoint(sessionID: "s", time: time, label: longLabel, cwd: cwd))
        #expect(kept.cwd == cwd && longLabel.hasPrefix(kept.label) && kept.label.count < longLabel.count && !kept.label.isEmpty)

        let longCWD = "/" + Array(repeating: "very-long-directory-name", count: 30).joined(separator: "/")
        let dropped = try roundTrip(MissedCheckpoint(sessionID: "s", time: time, label: "before: make", cwd: longCWD))
        #expect(dropped.cwd == nil && dropped.label == "before: make")
        let both = try roundTrip(MissedCheckpoint(sessionID: "s", time: time, label: longLabel, cwd: longCWD))
        #expect(both.cwd == nil && longLabel.hasPrefix(both.label) && both.label.utf8.count > 300)
    }

    @Test("label newlines and quotes cannot break the line format", .safety("M53"))
    func controlCharactersAreEscaped() throws {
        let record = MissedCheckpoint(sessionID: "s\n1", time: time, label: "a\"b\nc\u{0}d")
        let data = MissedCheckpointSpool.encode(record)
        #expect(data.dropLast().contains(UInt8(ascii: "\n")) == false)
        #expect(try MissedCheckpointSpool.decode(Data(data.dropLast())) == record)
    }

    @Test("append creates the directory 0700 and the file 0600")
    func appendCreatesPrivateFiles() throws {
        let dir = try TempDir()
        let result = MissedCheckpointSpool.append(
            MissedCheckpoint(sessionID: "s", time: time, label: "l"), directory: dir.url)
        #expect(result == .appended)
        #expect(mode(of: dir.url) == 0o700)
        #expect(mode(of: dir.spoolFile) == 0o600)
        #expect(try lines(of: dir.spoolFile).count == 1)
    }

    @Test("concurrent hooks never interleave records", .safety("M52"))
    func concurrentAppendsDoNotInterleave() throws {
        let dir = try TempDir()
        let url = dir.url
        let writers = 16
        let recordsPerWriter = 50
        let longLabel = String(repeating: "x", count: 400)  // near the 512-byte limit

        // Each append opens its own file description, as separate hook processes do.
        DispatchQueue.concurrentPerform(iterations: writers) { writer in
            for index in 0..<recordsPerWriter {
                let record = MissedCheckpoint(
                    sessionID: "w\(writer)", time: Date(timeIntervalSince1970: Double(index)),
                    label: "\(index) \(longLabel)")
                _ = MissedCheckpointSpool.append(record, directory: url)
            }
        }

        let records = try lines(of: dir.spoolFile).map { try MissedCheckpointSpool.decode($0) }
        #expect(records.count == writers * recordsPerWriter)
        var seen = Set<String>()
        for record in records {
            #expect(record.label.hasSuffix(longLabel))
            seen.insert("\(record.sessionID)/\(Int(record.time.timeIntervalSince1970))")
        }
        #expect(seen.count == writers * recordsPerWriter)
    }

    @Test("a full spool is left untouched", .safety("M56"))
    func fullSpoolIsNotAppended() throws {
        let dir = try TempDir()
        try FileManager.default.createDirectory(at: dir.url, withIntermediateDirectories: true)
        let filler = Data(repeating: UInt8(ascii: "\n"), count: MissedCheckpointSpool.maxFileBytes)
        try filler.write(to: dir.spoolFile)
        let result = MissedCheckpointSpool.append(
            MissedCheckpoint(sessionID: "s", time: time, label: "l"), directory: dir.url)
        #expect(result == .full)
        #expect(try Data(contentsOf: dir.spoolFile).count == MissedCheckpointSpool.maxFileBytes)
    }

    @Test("a symlink planted at the spool path is not followed", .safety("M54"))
    func symlinkIsNotFollowed() throws {
        let dir = try TempDir()
        try FileManager.default.createDirectory(at: dir.url, withIntermediateDirectories: true)
        let target = dir.url.appendingPathComponent("target")
        try Data().write(to: target)
        try FileManager.default.createSymbolicLink(at: dir.spoolFile, withDestinationURL: target)
        let result = MissedCheckpointSpool.append(
            MissedCheckpoint(sessionID: "s", time: time, label: "l"), directory: dir.url)
        #expect(result == .failed(ELOOP))
        #expect(try Data(contentsOf: target).isEmpty)
    }

    @Test("append is fast enough for the hook's 50 ms spool budget", .safety("R4"))
    func appendIsFast() async throws {
        try await TimingBudget.check(["spool append": .init(cpu: .milliseconds(50))]) { meter in
            let dir = try TempDir()
            let result = try meter.measureOnThread("spool append") {
                MissedCheckpointSpool.append(
                    MissedCheckpoint(sessionID: "s", time: time, label: "before: rm -rf dist"), directory: dir.url)
            }
            #expect(result == .appended)
        }
    }
}
