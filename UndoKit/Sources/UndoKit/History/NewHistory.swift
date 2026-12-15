import Darwin
import Foundation
import GRDB

/// Creates a history database whole, so that no start ever finds one half-made at its place.
///
/// SQLite switches a new file to WAL mode in a transaction with a rollback journal, and GRDB
/// commits its migrations table before our first migration: an agent killed in between left a
/// hot journal (which the read-only startup check cannot roll back: error 8 at every start) or a
/// table without our application id (refused as another application's). Both left the agent
/// degraded for good. Now the database is built under a temporary name in the same folder
/// (`history.creating-<UUID>.sqlite`) with every migration applied, WAL mode and our
/// application id, checkpointed and closed (no `-wal` or `-shm` left), flushed, then renamed into
/// place without replacing anything, and the folder flushed. A kill leaves either nothing at the
/// history's place or the complete database; the next open removes leftover temporary files.
enum NewHistory {
    static let prefix = "history.creating-"
    private static let suffixes = ["", "-wal", "-shm", "-journal"]

    /// Builds the database with `build` (which returns its open pool) at a temporary name, then puts
    /// it at `url`. Throws `OpenProblem.unrecognisedFiles` if anything is already there.
    static func createBlocking(at url: URL, build: (String) throws -> DatabasePool) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent("\(prefix)\(UUID().uuidString).sqlite")
        do {
            let pool = try build(temporary.path)
            try pool.writeWithoutTransaction { _ = try $0.checkpoint(.truncate) }
            try pool.close()
            try installBlocking(temporary, at: url)
        } catch {
            for suffix in suffixes { unlink(temporary.path + suffix) }
            throw error
        }
    }

    /// Puts a database made under a temporary name (closed, in WAL mode) at `url`: checks that its
    /// WAL is empty, removes its `-wal` and `-shm`, flushes it, renames it without replacing
    /// anything, and flushes the folder.
    static func installBlocking(_ temporary: URL, at url: URL) throws {
        var info = stat()
        if lstat(temporary.path + "-wal", &info) == 0, info.st_size > 0 {
            throw StoreFiles.Problem.system("checkpoint", path: temporary.lastPathComponent + "-wal", errno: EBUSY)
        }
        for suffix in ["-wal", "-shm"] where unlink(temporary.path + suffix) != 0 && errno != ENOENT {
            throw StoreFiles.Problem.system("unlink", path: temporary.lastPathComponent + suffix, errno: errno)
        }
        // A WAL or journal file without its database would be read as this database's.
        let present = suffixes.map { url.lastPathComponent + $0 }.filter { name in
            lstat(url.deletingLastPathComponent().path + "/" + name, &info) == 0 || errno != ENOENT
        }
        guard present.isEmpty else { throw Journal.OpenProblem.unrecognisedFiles(present) }
        try flush(temporary.path, "the new history")
        guard renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw Journal.OpenProblem.unrecognisedFiles([url.lastPathComponent]) }
            throw StoreFiles.Problem.system("renamex_np", path: url.lastPathComponent, errno: errno)
        }
        try flush(url.deletingLastPathComponent().path, "the data folder")
        DurableSteps.passed("history-in-place")
    }

    /// Removes temporary files of a creation that did not finish: exactly
    /// `history.creating-<UUID>.sqlite` (the UUID in its uppercase form) and its `-wal`, `-shm`
    /// and `-journal`, in `directory` only. Nothing else is touched.
    static func removeLeftoversBlocking(in directory: URL) throws {
        guard let stream = opendir(directory.path) else {
            if errno == ENOENT { return }
            throw StoreFiles.Problem.system("opendir", path: directory.path, errno: errno)
        }
        let names = StoreFiles.readNames(stream)
        closedir(stream)
        for name in names where isLeftover(name) {
            guard unlink(directory.path + "/" + name) == 0 || errno == ENOENT else {
                throw StoreFiles.Problem.system("unlink", path: name, errno: errno)
            }
        }
    }

    static func isLeftover(_ name: String) -> Bool {
        guard name.hasPrefix(prefix) else { return false }
        let rest = name.dropFirst(prefix.count)
        for suffix in suffixes {
            let ending = ".sqlite" + suffix
            guard rest.hasSuffix(ending) else { continue }
            let middle = String(rest.dropLast(ending.count))
            if let uuid = UUID(uuidString: middle), uuid.uuidString == middle { return true }
        }
        return false
    }

    private static func flush(_ path: String, _ what: String) throws {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw StoreFiles.Problem.system("open", path: what, errno: errno) }
        defer { close(fd) }
        guard fcntl(fd, F_FULLFSYNC) == 0 else { throw StoreFiles.Problem.system("F_FULLFSYNC", path: what, errno: errno) }
    }
}
