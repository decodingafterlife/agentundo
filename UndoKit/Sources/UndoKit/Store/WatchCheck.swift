import CoreServices
import Darwin
import Foundation

/// A file system object's identity: device and inode. Compared instead of paths, so symlinks and
/// firmlinks (`/Users` is also `/System/Volumes/Data/Users`) cannot make one directory look like two.
struct FileIdentity: Hashable, Sendable {
    var device: dev_t
    var inode: UInt64

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }
}

/// Why a folder cannot be watched. Nothing is copied or recorded in any of these cases.
public enum WatchRefusal: Error, Equatable, CustomStringConvertible {
    case notAbsolute(String)
    case notFound(String)
    case notADirectory(String)
    case otherVolume(folder: String, store: String)
    case notAPFS(folder: String, fileSystem: String)
    case containsStore(folder: String, data: String)
    case insideStore(folder: String, data: String)
    case alreadyWatched(String)
    /// The folder is inside a watched folder (its history is already kept there).
    case insideWatched(folder: String, watched: String)
    /// The folder contains a watched folder.
    case containsWatched(folder: String, watched: String)

    public var description: String {
        switch self {
        case .notAbsolute(let path): "\(path) is not an absolute path"
        case .notFound(let path): "\(path) does not exist"
        case .notADirectory(let path): "\(path) is not a folder"
        case .otherVolume(let folder, let store):
            "\(folder) is on a different volume than AgentUndo's copies (\(store)). Copies are APFS clones, which only work within one volume, so only folders on that volume can be watched."
        case .notAPFS(let folder, let fileSystem):
            "\(folder) is on a \(fileSystem) volume. Copies are APFS clones, so only folders on APFS can be watched."
        case .containsStore(let folder, let data):
            "\(folder) contains AgentUndo's own data (\(data)). Watching it would copy the copies; choose a folder that does not contain it."
        case .insideStore(let folder, let data):
            "\(folder) is inside AgentUndo's own data (\(data)) and cannot be watched."
        case .alreadyWatched(let path): "\(path) is already watched"
        case .insideWatched(let folder, let watched):
            "\(folder) is inside \(watched), which is already watched: its changes are already kept there."
        case .containsWatched(let folder, let watched):
            "\(folder) contains \(watched), which is already watched. Unwatch \(watched) first, then watch \(folder)."
        }
    }
}

/// A folder that passed the checks, described as the history records it.
struct WatchTarget: Sendable {
    /// The folder's path as the file system reports it (symlinks above it resolved).
    var path: String
    var identity: FileIdentity
    var caseSensitive: Bool
    var deviceUUID: String?
    /// The folder's identity, then each folder above it up to the root (through `..`).
    var chain: [FileIdentity] = []
}

enum WatchCheck {
    /// Checks that `path` can be watched with the store at `storeRoot` and the engine's data at
    /// `dataRoot` (both existing): a folder on the store's APFS volume that neither contains the
    /// engine's data nor lies inside it. Blocking.
    static func checkBlocking(_ path: String, storeRoot: String, dataRoot: String) throws -> WatchTarget {
        guard path.hasPrefix("/") else { throw WatchRefusal.notAbsolute(path) }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else {
            switch errno {
            case ENOENT: throw WatchRefusal.notFound(path)
            case ENOTDIR: throw WatchRefusal.notADirectory(path)
            default: throw StoreFiles.Problem.system("open", path: path, errno: errno)
            }
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw StoreFiles.Problem.system("fstat", path: path, errno: errno) }
        let canonical = try currentPath(of: fd, fallback: path)

        var store = stat()
        guard stat(storeRoot, &store) == 0 else { throw StoreFiles.Problem.system("stat", path: storeRoot, errno: errno) }
        guard info.st_dev == store.st_dev else { throw WatchRefusal.otherVolume(folder: canonical, store: storeRoot) }
        var volume = statfs()
        guard fstatfs(fd, &volume) == 0 else { throw StoreFiles.Problem.system("fstatfs", path: path, errno: errno) }
        let fileSystem = withUnsafeBytes(of: volume.f_fstypename) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        guard fileSystem == "apfs" else { throw WatchRefusal.notAPFS(folder: canonical, fileSystem: fileSystem) }

        let folderIdentity = FileIdentity(info)
        let data = try identityAndAncestors(of: dataRoot)
        if data.contains(folderIdentity) { throw WatchRefusal.containsStore(folder: canonical, data: dataRoot) }
        let dataIdentities = Set([try identity(of: dataRoot), try identity(of: storeRoot)])
        let chain = try identityAndAncestors(fd: fd, path: path)
        if !dataIdentities.isDisjoint(with: chain) {
            throw WatchRefusal.insideStore(folder: canonical, data: dataRoot)
        }

        errno = 0
        let caseValue = fpathconf(fd, _PC_CASE_SENSITIVE)
        if caseValue == -1 && errno != 0 { throw StoreFiles.Problem.system("fpathconf", path: path, errno: errno) }
        let uuid = FSEventsCopyUUIDForDevice(info.st_dev).flatMap { CFUUIDCreateString(nil, $0) as String? }
        return WatchTarget(path: canonical, identity: folderIdentity, caseSensitive: caseValue == 1, deviceUUID: uuid,
                           chain: chain)
    }

    /// Refuses a target that is a watched folder under another spelling, lies inside one or contains
    /// one, compared by device and inode so symlinks and firmlinks cannot get around it. Watched
    /// folders are examined with `stat` on each prefix of their stored (canonical) path: nothing is
    /// opened, so a folder macOS no longer lets AgentUndo read never shows a dialog here. A prefix
    /// that no longer exists cannot be the target or above it, and is passed over. Blocking.
    static func checkOverlapBlocking(_ target: WatchTarget, watched: [(path: String, rootInode: UInt64?)]) throws {
        let above = Set(target.chain.dropFirst())
        for folder in watched {
            var info = stat()
            if stat(folder.path, &info) == 0 {
                let identity = FileIdentity(info)
                if identity == target.identity { throw WatchRefusal.alreadyWatched(folder.path) }
                if above.contains(identity) { throw WatchRefusal.insideWatched(folder: target.path, watched: folder.path) }
            } else if errno != ENOENT && errno != ENOTDIR {
                throw StoreFiles.Problem.system("stat", path: folder.path, errno: errno)
            }
            var prefix = ""
            for component in folder.path.split(separator: "/", omittingEmptySubsequences: true).dropLast() {
                prefix += "/" + component
                guard stat(prefix, &info) == 0 else {
                    if errno == ENOENT || errno == ENOTDIR { break }
                    throw StoreFiles.Problem.system("stat", path: prefix, errno: errno)
                }
                if FileIdentity(info) == target.identity {
                    throw WatchRefusal.containsWatched(folder: target.path, watched: folder.path)
                }
            }
        }
    }

    static func identity(of path: String) throws -> FileIdentity {
        var info = stat()
        guard stat(path, &info) == 0 else { throw StoreFiles.Problem.system("stat", path: path, errno: errno) }
        return FileIdentity(info)
    }

    static func identityAndAncestors(of path: String) throws -> [FileIdentity] {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw StoreFiles.Problem.system("open", path: path, errno: errno) }
        defer { close(fd) }
        return try identityAndAncestors(fd: fd, path: path)
    }

    /// The directory's identity and those of every directory above it, by following `..` (which the
    /// kernel resolves across mount points and firmlinks) up to the root.
    static func identityAndAncestors(fd: Int32, path: String) throws -> [FileIdentity] {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw StoreFiles.Problem.system("fstat", path: path, errno: errno) }
        var identities = [FileIdentity(info)]
        var current = dup(fd)
        defer { close(current) }
        for _ in 0..<4096 {
            let parent = openat(current, "..", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard parent >= 0 else { throw StoreFiles.Problem.system("openat ..", path: path, errno: errno) }
            close(current)
            current = parent
            guard fstat(current, &info) == 0 else { throw StoreFiles.Problem.system("fstat", path: path, errno: errno) }
            let identity = FileIdentity(info)
            if identity == identities.last { return identities }
            identities.append(identity)
        }
        throw StoreFiles.Problem.system("openat ..", path: path, errno: ELOOP)
    }

    /// The path the file system reports for an open file (`F_GETPATH`).
    static func currentPath(of fd: Int32, fallback: String) throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else {
            throw StoreFiles.Problem.system("F_GETPATH", path: fallback, errno: errno)
        }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
