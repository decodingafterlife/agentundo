import Darwin
import Foundation

/// The result of checking the store's copies against the history (`Journal.checkCopies`).
public struct CopyCheck: Sendable, Equatable {
    struct Copy: Sendable {
        var storedPath: String
        var kind: EntryKind
        var size: Int64?
    }

    public var checked = 0
    /// Copies in store folders that could not be opened: not checked, never flagged.
    public var unchecked = 0
    /// Stored paths with nothing there.
    public var missing: [String] = []
    /// Stored paths holding another kind of item, or a file of another size.
    public var damaged: [String] = []
    /// Entries newly flagged `missing_copy`.
    public var marked = 0

    /// Checks each copy with `fstatat` (no follow) from a descriptor of its folder, opened one
    /// component at a time from the store root, so long paths and symlinks are no problem. Copies come
    /// sorted, so each folder is opened once.
    static func runBlocking(_ copies: [Copy], root: String) throws -> CopyCheck {
        var check = CopyCheck()
        let rootFD = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else {
            // No store at all (removed, or never created before a recovery): every copy is missing.
            guard errno == ENOENT else { throw StoreFiles.Problem.system("open", path: root, errno: errno) }
            check.checked = copies.count
            check.missing = copies.map(\.storedPath)
            return check
        }
        defer { close(rootFD) }
        var openFolder: String?
        var folderFD: Int32 = -1  // -1 with `openFolder` set: that folder is missing; -2: unreadable
        defer { if folderFD >= 0 { close(folderFD) } }
        for copy in copies {
            let components = copy.storedPath.split(separator: "/").map(String.init)
            guard let name = components.last else { continue }
            let folder = components.dropLast().joined(separator: "/")
            if folder != openFolder {
                if folderFD >= 0 { close(folderFD) }
                folderFD = try openFolderBlocking(components.dropLast(), rootFD: rootFD, path: folder)
                openFolder = folder
            }
            if folderFD == -2 {
                check.unchecked += 1
                continue
            }
            check.checked += 1
            if folderFD == -1 {
                check.missing.append(copy.storedPath)
                continue
            }
            var info = stat()
            guard fstatat(folderFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                guard errno == ENOENT || errno == ENOTDIR else {
                    throw StoreFiles.Problem.system("fstatat", path: copy.storedPath, errno: errno)
                }
                check.missing.append(copy.storedPath)
                continue
            }
            let type = info.st_mode & S_IFMT
            let kindMatches = switch copy.kind {
            case .file: type == S_IFREG && (copy.size == nil || Int64(info.st_size) == copy.size)
            case .dir: type == S_IFDIR
            case .symlink: type == S_IFLNK
            case .deleted: true
            }
            if !kindMatches { check.damaged.append(copy.storedPath) }
        }
        return check
    }

    /// The folder's descriptor; -1 if it (or a folder above it) is missing, -2 if it cannot be
    /// opened for another reason (permissions): then its copies are not judged.
    private static func openFolderBlocking(_ components: ArraySlice<String>, rootFD: Int32, path: String) throws -> Int32 {
        var fd = dup(rootFD)
        guard fd >= 0 else { throw StoreFiles.Problem.system("dup", path: path, errno: errno) }
        for component in components {
            let child = openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let code = errno
            close(fd)
            guard child >= 0 else {
                if code == ENOENT || code == ENOTDIR { return -1 }
                if code == EACCES || code == EPERM { return -2 }
                throw StoreFiles.Problem.system("openat", path: path, errno: code)
            }
            fd = child
        }
        return fd
    }
}
