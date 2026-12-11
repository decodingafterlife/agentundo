import Darwin

/// The data folder (`~/Library/Application Support/AgentUndo`): created at first start, before the
/// history database, which SQLite cannot create in a missing directory.
public enum DataFolder {
    public enum Problem: Error, Equatable, CustomStringConvertible {
        /// Something other than a directory is at the data folder's path.
        case notADirectory(String)
        /// A symbolic link is at the data folder's path: never followed, so the history and every
        /// stored copy cannot be redirected somewhere else.
        case symbolicLink(String)
        /// The data folder belongs to another user.
        case wrongOwner(String, uid: uid_t)

        public var description: String {
            switch self {
            case .notADirectory(let path): "the data folder \(path) is not a folder"
            case .symbolicLink(let path): "the data folder \(path) is a symbolic link; remove it so AgentUndo can create the folder"
            case .wrongOwner(let path, let uid): "the data folder \(path) belongs to another user (uid \(uid))"
            }
        }
    }

    /// Creates the folder with mode 0700 if missing (its parent must exist), never through a
    /// symbolic link, and makes an existing one owner-only.
    static func prepareBlocking(_ path: String) throws {
        if mkdir(path, 0o700) != 0 && errno != EEXIST {
            throw StoreFiles.Problem.system("mkdir", path: path, errno: errno)
        }
        var info = stat()
        guard lstat(path, &info) == 0 else { throw StoreFiles.Problem.system("lstat", path: path, errno: errno) }
        if info.st_mode & S_IFMT == S_IFLNK { throw Problem.symbolicLink(path) }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw Problem.notADirectory(path) }
        // Opened without following, and checked again through the descriptor: a swap between the
        // lstat and the open is refused, not followed.
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP { throw Problem.symbolicLink(path) }
            if errno == ENOTDIR { throw Problem.notADirectory(path) }
            throw StoreFiles.Problem.system("open", path: path, errno: errno)
        }
        defer { close(fd) }
        guard fstat(fd, &info) == 0 else { throw StoreFiles.Problem.system("fstat", path: path, errno: errno) }
        guard info.st_uid == getuid() else { throw Problem.wrongOwner(path, uid: info.st_uid) }
        if info.st_mode & 0o077 != 0, fchmod(fd, 0o700) != 0 {
            throw StoreFiles.Problem.system("fchmod", path: path, errno: errno)
        }
    }
}
