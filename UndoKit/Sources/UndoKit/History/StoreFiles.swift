import Darwin
import Foundation

/// Where copies live in the store: `<store>/<folder uuid>/<snapshot uuid>/<relative path>`. A snapshot
/// is written into `<snapshot uuid>.partial` and renamed to `<snapshot uuid>` once complete.
/// Entries' `stored_path` is relative to the store root.
public struct StoreLayout: Sendable, Equatable {
    public let root: String

    public init(root: URL) {
        self.root = root.path
    }

    public func folderDirectory(_ folderUUID: String) -> String {
        root + "/" + folderUUID
    }

    public func partialDirectory(_ pending: PendingSnapshot) -> String {
        folderDirectory(pending.folderUUID) + "/" + pending.uuid + Self.partialSuffix
    }

    public func snapshotDirectory(_ pending: PendingSnapshot) -> String {
        folderDirectory(pending.folderUUID) + "/" + pending.uuid
    }

    /// The `stored_path` of a copy of `relativePath` in a snapshot.
    public static func storedPath(_ pending: PendingSnapshot, relativePath: String) -> String {
        pending.folderUUID + "/" + pending.uuid + "/" + relativePath
    }

    /// Absolute path of a stored path.
    public func path(of storedPath: String) -> String {
        root + "/" + storedPath
    }

    static let partialSuffix = ".partial"

    /// Whether `name` is a UUID in the form we generate (`UUID().uuidString`). Names from the
    /// database are checked before they are used to build a path to delete.
    static func isOurUUID(_ name: String) -> Bool {
        UUID(uuidString: name)?.uuidString == name
    }
}

/// Blocking file work in the store. Runs on a private serial queue and is awaited, so it never
/// blocks Swift concurrency's thread pool. Paths are passed to Darwin calls as is: names in the
/// store are copies of names in watched folders, and Foundation's path conversion can change
/// their form.
public enum StoreFiles {
    public enum Problem: Error, Equatable, CustomStringConvertible {
        case system(String, path: String, errno: Int32)
        case notADirectory(String)

        public var description: String {
            switch self {
            case .system(let call, let path, let code): "\(call) failed for \(path): \(String(cString: strerror(code)))"
            case .notADirectory(let path): "not a directory: \(path)"
            }
        }
    }

    private static let queue = DispatchQueue(label: "UndoKit.StoreFiles")

    static func perform<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body() }) }
        }
    }

    // MARK: Writing a snapshot

    /// Creates the snapshot's `.partial` directory (and its folder directory if needed).
    /// Step 2 of writing a snapshot: copies go inside it.
    public static func makePartialDirectory(_ pending: PendingSnapshot, in layout: StoreLayout) async throws -> String {
        try await perform {
            for directory in [layout.root, layout.folderDirectory(pending.folderUUID)] {
                if mkdir(directory, 0o700) != 0 && errno != EEXIST {
                    throw Problem.system("mkdir", path: directory, errno: errno)
                }
            }
            let partial = layout.partialDirectory(pending)
            guard mkdir(partial, 0o700) == 0 else { throw Problem.system("mkdir", path: partial, errno: errno) }
            return partial
        }
    }

    /// Step 3 of writing a snapshot: makes its copies durable and ordered, then renames `.partial` to
    /// the final name, and orders the rename before anything written afterwards (the database commit
    /// of step 4). `F_BARRIERFSYNC` flushes and issues a barrier: every write before it reaches the
    /// disk before any write after it. The store and the database are on one volume, so one barrier
    /// orders both. Never replaces an existing directory.
    public static func publish(_ pending: PendingSnapshot, in layout: StoreLayout) async throws {
        try await perform {
            let partial = layout.partialDirectory(pending)
            let final = layout.snapshotDirectory(pending)
            try barrier(partial)
            guard renamex_np(partial, final, UInt32(RENAME_EXCL)) == 0 else {
                throw Problem.system("rename", path: partial, errno: errno)
            }
            try barrier(layout.folderDirectory(pending.folderUUID))
        }
    }

    static func barrier(_ path: String) throws {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Problem.system("open", path: path, errno: errno) }
        defer { close(fd) }
        guard fcntl(fd, F_BARRIERFSYNC) == 0 else { throw Problem.system("F_BARRIERFSYNC", path: path, errno: errno) }
    }

    // MARK: Removing

    /// Removes a directory tree we own (an interrupted snapshot), without following symlinks.
    /// A path that does not exist is fine. Blocking: only call inside `perform`.
    static func removeTreeBlocking(_ path: String) throws {
        var info = stat()
        if lstat(path, &info) != 0 {
            if errno == ENOENT { return }
            throw Problem.system("lstat", path: path, errno: errno)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw Problem.notADirectory(path) }
        try removeContentsBlocking(path)
    }

    /// Deletes a directory and everything in it. Entries are examined with `lstat`, so a symlink is
    /// deleted as a link and never followed. (Not `removefile`: older SDKs do not expose it to Swift.)
    private static func removeContentsBlocking(_ directory: String) throws {
        for name in try namesBlocking(in: directory) ?? [] {
            let path = directory + "/" + name
            var info = stat()
            guard lstat(path, &info) == 0 else {
                if errno == ENOENT { continue }
                throw Problem.system("lstat", path: path, errno: errno)
            }
            if info.st_mode & S_IFMT == S_IFDIR {
                try removeContentsBlocking(path)
            } else if unlink(path) != 0 && errno != ENOENT {
                throw Problem.system("unlink", path: path, errno: errno)
            }
        }
        guard rmdir(directory) == 0 || errno == ENOENT else {
            throw Problem.system("rmdir", path: directory, errno: errno)
        }
    }

    /// What happened to one copy that was due for deletion.
    enum CopyRemoval: Equatable {
        case removed
        case alreadyGone
        /// A directory that still has contents: kept (its contents are other copies).
        case keptNonEmptyDirectory
    }

    /// Deletes one store copy (a file, a symlink, or an empty directory), then removes the
    /// directories above it that became empty, up to but not including the folder directory.
    /// Blocking: only call inside `perform`.
    static func removeCopyBlocking(_ storedPath: String, in layout: StoreLayout) throws -> CopyRemoval {
        let path = layout.path(of: storedPath)
        var info = stat()
        if lstat(path, &info) != 0 {
            guard errno == ENOENT else { throw Problem.system("lstat", path: path, errno: errno) }
            removeEmptyParents(of: storedPath, in: layout)
            return .alreadyGone
        }
        if info.st_mode & S_IFMT == S_IFDIR {
            if rmdir(path) != 0 {
                if errno == ENOTEMPTY || errno == EEXIST { return .keptNonEmptyDirectory }
                throw Problem.system("rmdir", path: path, errno: errno)
            }
        } else if unlink(path) != 0 {
            throw Problem.system("unlink", path: path, errno: errno)
        }
        removeEmptyParents(of: storedPath, in: layout)
        return .removed
    }

    /// Removes now-empty directories between a copy and its folder directory: an emptied snapshot
    /// directory must not linger, or the startup check would report it as unrecognised.
    private static func removeEmptyParents(of storedPath: String, in layout: StoreLayout) {
        var components = storedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        components.removeLast()
        while components.count >= 2 {
            let directory = layout.path(of: components.joined(separator: "/"))
            if rmdir(directory) != 0 { return }  // not empty (or already gone): stop here
            components.removeLast()
        }
    }

    // MARK: Scanning

    /// Names in a directory, exactly as stored. Nil if the directory does not exist.
    /// Blocking: only call inside `perform`.
    static func namesBlocking(in directory: String) throws -> [String]? {
        guard let stream = opendir(directory) else {
            if errno == ENOENT { return nil }
            throw Problem.system("opendir", path: directory, errno: errno)
        }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(decoding: bytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }

    static func isDirectoryBlocking(_ path: String) throws -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw Problem.system("lstat", path: path, errno: errno) }
        return info.st_mode & S_IFMT == S_IFDIR
    }

    /// Whether something exists at `path` (without following a final symlink). Throws on any error
    /// other than "does not exist", so an unreadable store is never taken for a missing one.
    static func existsBlocking(_ path: String) throws -> Bool {
        var info = stat()
        if lstat(path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw Problem.system("lstat", path: path, errno: errno)
    }

    /// Disk space allocated to a file or directory tree, without following symlinks. Clones share
    /// blocks with their originals, so this is the most the item could free, not what it adds.
    /// Blocking: only call inside `perform`.
    static func allocatedBytesBlocking(_ path: String) throws -> Int64 {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw Problem.system("lstat", path: path, errno: errno) }
        var total = Int64(info.st_blocks) * 512
        if info.st_mode & S_IFMT == S_IFDIR, let names = try namesBlocking(in: path) {
            for name in names { total += try allocatedBytesBlocking(path + "/" + name) }
        }
        return total
    }
}
