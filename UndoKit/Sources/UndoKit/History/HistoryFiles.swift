import Foundation

/// The watched folders, kept as a property list next to the database and rewritten whenever a folder
/// is added. If the database is damaged and no backup is usable, a new database starts with these
/// folders instead of forgetting them.
public enum FolderList {
    public struct Entry: Codable, Sendable, Equatable {
        public var uuid: String
        public var path: String
        public var rootKey: String
        public var deviceUUID: String?
        public var caseSensitive: Bool
        /// Nanoseconds since 1970, as in the database.
        public var addedAt: Int64
        public var ignoreRules: String
    }

    static func write(_ entries: [Entry], to url: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        try encoder.encode(entries).write(to: url, options: [.atomic])
    }

    /// The folders in the list; empty if there is no list. Throws if the list exists but cannot be
    /// read, rather than pretending no folders are watched.
    static func read(from url: URL) throws -> [Entry] {
        try readIfPresent(from: url) ?? []
    }

    /// The folders in the list, or nil if there is no list (which says nothing about what is
    /// watched, unlike an empty list).
    static func readIfPresent(from url: URL) throws -> [Entry]? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
        return try PropertyListDecoder().decode([Entry].self, from: data)
    }
}

/// Names and order of the daily database backups: `history-<yyyyMMdd'T'HHmmss.SSS'Z'>.sqlite`.
enum HistoryBackups {
    struct Backup: Equatable {
        var url: URL
        var takenAt: Date
    }

    private static let prefix = "history-"
    private static let suffix = ".sqlite"

    private static func formatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss.SSS'Z'"
        return formatter
    }

    static func fileName(for date: Date) -> String {
        prefix + formatter().string(from: date) + suffix
    }

    /// Our backups in `directory`, newest first. Other files are ignored. No directory: none.
    static func list(in directory: URL) throws -> [Backup] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        let formatter = formatter()
        return names.compactMap { name -> Backup? in
            guard name.hasPrefix(prefix), name.hasSuffix(suffix),
                  let date = formatter.date(from: String(name.dropFirst(prefix.count).dropLast(suffix.count)))
            else { return nil }
            return Backup(url: directory.appendingPathComponent(name), takenAt: date)
        }
        .sorted { $0.takenAt > $1.takenAt }
    }
}
