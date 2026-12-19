import Darwin
import Foundation

/// Claude Code's user settings file, read and replaced safely:
/// - `$CLAUDE_CONFIG_DIR/settings.json`, else `~/.claude/settings.json`; a symlink (dotfiles) is
///   followed and the file it points to is written, the link kept;
/// - a file that is not strict JSON, or whose types on the way to our entries are not what Claude
///   Code expects, is refused and left as it is;
/// - before a change, the file is copied to a backup in our data folder (the newest five kept);
/// - the new text goes to a temporary file beside it (the file's mode, flushed), which is renamed
///   over it only if the file has not changed since it was read; otherwise everything is read
///   and done again, a few times.
struct ClaudeSettingsFile {
    /// Largest settings file read.
    static let maximumSize = 10 * 1024 * 1024
    static let keptBackups = 5
    static let attempts = 3

    enum Problem: Error, Equatable, CustomStringConvertible {
        case invalidJSON(path: String, ClaudeJSON.ParseError)
        case unexpected(path: String, ClaudeHookSettings.Problem)
        case tooLarge(path: String)
        case notAFile(path: String)
        case keptChanging(path: String)
        case system(String, path: String, errno: Int32)

        var description: String {
            switch self {
            case .invalidJSON(let path, let error):
                "\(path) is not valid JSON (\(error)); fix it, then run this again. Nothing was changed."
            case .unexpected(let path, let problem):
                "in \(path), \(problem); fix it, then run this again. Nothing was changed."
            case .tooLarge(let path): "\(path) is over 10 MB; nothing was changed."
            case .notAFile(let path): "\(path) is not a regular file; nothing was changed."
            case .keptChanging(let path):
                "\(path) kept changing while it was being updated (Claude Code writing it?); nothing was changed. Try again."
            case .system(let call, let path, let code): "\(call) \(path): \(String(cString: strerror(code)))"
            }
        }
    }

    /// The settings file's path (the link, if it is one).
    let path: String
    /// Where backups go (`<data folder>/claude-settings-backups`).
    let backupDirectory: String
    /// Tests only: runs after the new text is written, before the file is checked and replaced
    /// (with the attempt number), to change the file meanwhile.
    var beforeReplace: ((Int) -> Void)?

    init(path: String, backupDirectory: String, beforeReplace: ((Int) -> Void)? = nil) {
        self.path = path
        self.backupDirectory = backupDirectory
        self.beforeReplace = beforeReplace
    }

    static func location(home: String, environment: [String: String], currentDirectory: String) -> String {
        configDirectory(home: home, environment: environment, currentDirectory: currentDirectory) + "/settings.json"
    }

    /// Claude Code's configuration folder: `CLAUDE_CONFIG_DIR`, else `~/.claude`.
    static func configDirectory(home: String, environment: [String: String], currentDirectory: String) -> String {
        if let directory = environment["CLAUDE_CONFIG_DIR"], !directory.isEmpty {
            return directory.hasPrefix("/") ? directory : currentDirectory + "/" + directory
        }
        return home + "/.claude"
    }

    struct Outcome: Equatable {
        var changes: [String: ClaudeHookSettings.Change]
        var changed: Bool
        var backup: String?
        /// The file written: `path`, or the file its symlink points to.
        var written: String
        var hooksDisabled: Bool
        /// The executables our handlers named before the change.
        var previousExecutables: [String]
    }

    /// One read and its identity, to notice a write by someone else before replacing the file.
    private struct Read {
        var real: String
        var data: Data?
        var identity: [Int64]?
        var mode: mode_t
    }

    /// Reads the file, applies `edit` and writes the result if it differs.
    func update(_ edit: (ClaudeJSON) throws(ClaudeHookSettings.Problem) -> (ClaudeJSON, [String: ClaudeHookSettings.Change]))
        throws(Problem) -> Outcome
    {
        for attempt in 0..<Self.attempts {
            let read = try readCurrent()
            var root = ClaudeJSON.object([])
            var text = ""
            var bom = false
            if var data = read.data {
                if data.starts(with: [0xEF, 0xBB, 0xBF]) {
                    bom = true
                    data.removeFirst(3)
                }
                text = String(decoding: data, as: UTF8.self)
                // An empty file is an empty object: there is nothing in it to lose.
                if !text.allSatisfy(\.isWhitespace) {
                    do { root = try ClaudeJSON.parse(data) } catch { throw .invalidJSON(path: path, error) }
                }
            }
            let edited: (ClaudeJSON, [String: ClaudeHookSettings.Change])
            do { edited = try edit(root) } catch { throw .unexpected(path: path, error) }
            var outcome = Outcome(changes: edited.1, changed: edited.0 != root, backup: nil, written: read.real,
                                  hooksDisabled: ClaudeHookSettings.hooksDisabled(edited.0),
                                  previousExecutables: ClaudeHookSettings.installedExecutables(in: root))
            guard outcome.changed else { return outcome }
            var newText = edited.0.serialized(indent: ClaudeJSON.indent(of: text))
            if read.data == nil || text.hasSuffix("\n") { newText += "\n" }
            let bytes = Data((bom ? [0xEF, 0xBB, 0xBF] : []) + Array(newText.utf8))
            if let original = read.data { outcome.backup = try backUp(original) }
            if try replace(read, with: bytes, attempt: attempt) { return outcome }
        }
        throw .keptChanging(path: path)
    }

    private func readCurrent() throws(Problem) -> Read {
        var info = stat()
        var real = path
        if lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK {
            guard let resolved = realpath(path, nil) else {
                // A link to nothing: the file it names is created.
                let target = try linkTarget()
                return Read(real: target, data: nil, identity: nil, mode: 0o600)
            }
            defer { free(resolved) }
            real = String(cString: resolved)
        }
        let fd = open(real, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return Read(real: real, data: nil, identity: nil, mode: 0o600) }
            throw .system("open", path: real, errno: errno)
        }
        defer { close(fd) }
        guard fstat(fd, &info) == 0 else { throw .system("fstat", path: real, errno: errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw .notAFile(path: real) }
        guard info.st_size <= Self.maximumSize else { throw .tooLarge(path: real) }
        var data = Data(count: Int(info.st_size))
        var total = 0
        while total < data.count {
            let count = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + total, $0.count - total) }
            if count < 0 { if errno == EINTR { continue }; throw .system("read", path: real, errno: errno) }
            if count == 0 { break }
            total += count
        }
        data.count = total
        return Read(real: real, data: data, identity: Self.identity(info), mode: info.st_mode & 0o7777)
    }

    /// The absolute path a dangling symlink names.
    private func linkTarget() throws(Problem) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let count = readlink(path, &buffer, buffer.count - 1)
        guard count > 0 else { throw .system("readlink", path: path, errno: errno) }
        let target = String(decoding: buffer[..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if target.hasPrefix("/") { return target }
        return String(path[..<(path.lastIndex(of: "/") ?? path.startIndex)]) + "/" + target
    }

    private static func identity(_ info: stat) -> [Int64] {
        [Int64(info.st_dev), Int64(bitPattern: info.st_ino), Int64(info.st_size),
         Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec)]
    }

    /// Writes `bytes` to a temporary file beside the file and renames it over the file, unless the
    /// file changed since `read` (then false, nothing changed).
    private func replace(_ read: Read, with bytes: Data, attempt: Int) throws(Problem) -> Bool {
        let directory = String(read.real[..<(read.real.lastIndex(of: "/") ?? read.real.startIndex)])
        if read.data == nil, mkdir(directory, 0o700) != 0, errno != EEXIST {
            throw .system("mkdir", path: directory, errno: errno)
        }
        let temporary = directory + "/.settings.json.agentundo-\(UUID().uuidString).tmp"
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, read.mode)
        guard fd >= 0 else { throw .system("open", path: temporary, errno: errno) }
        var keep = false
        defer { if !keep { unlink(temporary) } }
        do {
            defer { close(fd) }
            guard fchmod(fd, read.mode) == 0 else { throw Problem.system("fchmod", path: temporary, errno: errno) }
            var written = 0
            while written < bytes.count {
                let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + written, $0.count - written) }
                if count < 0 { if errno == EINTR { continue }; throw Problem.system("write", path: temporary, errno: errno) }
                written += count
            }
            guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else { throw Problem.system("fsync", path: temporary, errno: errno) }
        } catch let problem as Problem {
            throw problem
        } catch {
            throw .system("write", path: temporary, errno: EIO)
        }
        beforeReplace?(attempt)
        var now = stat()
        if let identity = read.identity {
            guard lstat(read.real, &now) == 0, Self.identity(now) == identity else { return false }
            guard rename(temporary, read.real) == 0 else { throw .system("rename", path: read.real, errno: errno) }
        } else {
            // There was no file: one created meanwhile is not replaced.
            guard renamex_np(temporary, read.real, UInt32(RENAME_EXCL)) == 0 else {
                if errno == EEXIST { return false }
                throw .system("rename", path: read.real, errno: errno)
            }
        }
        keep = true
        let directoryFD = open(directory, O_RDONLY | O_CLOEXEC)
        if directoryFD >= 0 {
            _ = fsync(directoryFD)
            close(directoryFD)
        }
        return true
    }

    /// Copies the file's bytes to a new backup (mode 0600) and keeps the newest `keptBackups`.
    private func backUp(_ data: Data) throws(Problem) -> String {
        if mkdir(backupDirectory, 0o700) != 0, errno != EEXIST {
            throw .system("mkdir", path: backupDirectory, errno: errno)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss.SSS'Z'"
        let name = "settings-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(8)).json"
        let backup = backupDirectory + "/" + name
        let fd = open(backup, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw .system("open", path: backup, errno: errno) }
        defer { close(fd) }
        var written = 0
        while written < data.count {
            let count = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + written, $0.count - written) }
            if count < 0 { if errno == EINTR { continue }; throw .system("write", path: backup, errno: errno) }
            written += count
        }
        guard fsync(fd) == 0 else { throw .system("fsync", path: backup, errno: errno) }
        // Names sort by time: the oldest past the newest five go.
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: backupDirectory)) ?? [])
            .filter { $0.hasPrefix("settings-") && $0.hasSuffix(".json") }.sorted()
        for old in names.dropLast(Self.keptBackups) { unlink(backupDirectory + "/" + old) }
        return backup
    }

    /// The file's current text parsed, for checks that only read it. Nil when there is no file.
    func readOnly() throws(Problem) -> ClaudeJSON? {
        let read = try readCurrent()
        guard var data = read.data else { return nil }
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { data.removeFirst(3) }
        if data.allSatisfy({ [0x20, 0x09, 0x0A, 0x0D].contains($0) }) { return .object([]) }
        do { return try ClaudeJSON.parse(data) } catch { throw .invalidJSON(path: path, error) }
    }
}
