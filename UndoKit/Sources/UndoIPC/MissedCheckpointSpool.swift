import Darwin
import Foundation

/// A checkpoint the hook could not deliver because the agent did not answer in time.
/// Only these fields are ever written: never a command's arguments beyond the label, file names or
/// content. `cwd` (the agent session's working directory, absolute) says which watched folder the
/// checkpoint is for; it stays in this owner-only local file and is never sent anywhere.
public struct MissedCheckpoint: Codable, Equatable, Sendable {
    public var sessionID: String
    public var time: Date
    public var label: String
    public var cwd: String?

    public init(sessionID: String, time: Date, label: String, cwd: String? = nil) {
        self.sessionID = sessionID
        self.time = time
        self.label = label
        self.cwd = cwd
    }

    enum CodingKeys: String, CodingKey {
        case sessionID = "session_id"
        case time
        case label
        case cwd
    }
}

/// Append-only JSON Lines spool of missed checkpoints, written by the hook and ingested by the agent.
///
/// Each record is one line of at most `maxRecordBytes` bytes (newline included), written with a single
/// `write(2)` on a descriptor opened with `O_APPEND`, so records from concurrent hooks never interleave.
public enum MissedCheckpointSpool {
    public static let fileName = "missed-checkpoints.jsonl"
    public static let maxRecordBytes = 512
    public static let maxFileBytes = 1_048_576
    static let maxSessionIDBytes = 128

    public enum AppendResult: Equatable, Sendable {
        case appended
        /// The spool is at or over `maxFileBytes`; nothing was written.
        case full
        /// An `errno` value; nothing usable was written.
        case failed(Int32)
    }

    /// The spool directory: `~/Library/Application Support/AgentUndo`.
    public static func defaultDirectory() -> URL? {
        AgentUndoDirectories.applicationSupport
    }

    /// Appends one record. Never throws and never blocks on anything but local file I/O.
    public static func append(_ record: MissedCheckpoint, directory: URL) -> AppendResult {
        let line = encode(record)
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            return .failed(Int32((error as NSError).code == NSFileWriteNoPermissionError ? EACCES : EIO))
        }

        let path = directory.appendingPathComponent(fileName).path
        // O_NOFOLLOW: never write through a symlink planted at the spool path.
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return .failed(errno) }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0 else { return .failed(errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { return .failed(EFTYPE) }
        guard info.st_size < maxFileBytes else { return .full }

        let written = line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        if written == line.count { return .appended }
        return .failed(written < 0 ? errno : EIO)
    }

    /// Encodes a record as one JSON line (ending in "\n") of at most `maxRecordBytes` bytes.
    /// An over-long session ID is shortened at a character boundary. If the line is still too long,
    /// the label is shortened first; if it does not fit even with an empty label, `cwd` is dropped
    /// (never truncated: a shortened path would name another folder) and the label is shortened to
    /// fit without it. A `cwd` that is not an absolute path is dropped.
    public static func encode(_ record: MissedCheckpoint) -> Data {
        var record = record
        record.sessionID = truncated(record.sessionID, toUTF8Bytes: maxSessionIDBytes)
        if let cwd = record.cwd, !cwd.hasPrefix("/") { record.cwd = nil }
        if record.cwd != nil {
            var bare = record
            bare.label = ""
            if jsonLine(bare).count + 1 > maxRecordBytes { record.cwd = nil }
        }
        return fitted(record)
    }

    /// Shortens the label until the line fits.
    private static func fitted(_ record: MissedCheckpoint) -> Data {
        var record = record
        var json = jsonLine(record)
        while json.count + 1 > maxRecordBytes, !record.label.isEmpty {
            let excess = json.count + 1 - maxRecordBytes
            let target = max(0, record.label.utf8.count - excess)
            record.label = truncated(record.label, toUTF8Bytes: target)
            json = jsonLine(record)
            if json.count + 1 > maxRecordBytes, record.label.utf8.count == target {
                // Escaping made it longer than counted: drop one more character and retry.
                record.label = String(record.label.dropLast())
                json = jsonLine(record)
            }
        }
        return json + Data([UInt8(ascii: "\n")])
    }

    public static func decode(_ line: Data) throws -> MissedCheckpoint {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) {
                return date
            }
            return try Date(text, strategy: Date.ISO8601FormatStyle())
        }
        return try decoder.decode(MissedCheckpoint.self, from: line)
    }

    private static func jsonLine(_ record: MissedCheckpoint) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        // Encoding plain values cannot fail; fall back to a minimal valid line regardless.
        return (try? encoder.encode(record)) ?? Data(#"{"label":"","session_id":"","time":""}"#.utf8)
    }

    private static func truncated(_ string: String, toUTF8Bytes limit: Int) -> String {
        guard string.utf8.count > limit else { return string }
        var result = ""
        var bytes = 0
        for character in string {
            let size = character.utf8.count
            if bytes + size > limit { break }
            result.append(character)
            bytes += size
        }
        return result
    }
}
