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
        path(of: Self.partialRelative(pending))
    }

    public func snapshotDirectory(_ pending: PendingSnapshot) -> String {
        path(of: Self.snapshotRelative(pending))
    }

    /// Store-relative paths of a snapshot's directories.
    static func partialRelative(_ pending: PendingSnapshot) -> String {
        pending.folderUUID + "/" + pending.uuid + partialSuffix
    }

    static func snapshotRelative(_ pending: PendingSnapshot) -> String {
        pending.folderUUID + "/" + pending.uuid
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
/// blocks Swift concurrency's thread pool. Names are passed to Darwin calls as is: names in the
/// store are copies of names in watched folders, and Foundation's path conversion can change
/// their form.
///
/// Every work item runs with dataless-file materialization turned off for its thread: if something
/// touches an iCloud placeholder despite the `SF_DATALESS` checks, it fails instead of downloading.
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
            queue.async { continuation.resume(with: Result { try withoutMaterializing(body) }) }
        }
    }

    /// Runs `body` with dataless-file materialization off for the current thread, then puts the
    /// thread's previous policy back (queue threads are shared).
    static func withoutMaterializing<T>(_ body: () throws -> T) throws -> T {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(type, IOPOL_SCOPE_THREAD)
        guard previous >= 0 else { throw Problem.system("getiopolicy_np", path: "", errno: errno) }
        guard setiopolicy_np(type, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            throw Problem.system("setiopolicy_np", path: "", errno: errno)
        }
        defer { setiopolicy_np(type, IOPOL_SCOPE_THREAD, previous) }
        return try body()
    }

    // MARK: The store root

    /// The extended attribute that holds a sticky Time Machine exclusion (it moves with the item).
    static let backupExclusionAttribute = "com.apple.metadata:com_apple_backup_excludeItem"

    /// Creates the store root (mode 0700) if needed and excludes it from Time Machine with a sticky
    /// exclusion: its clones share blocks on this disk but would be backed up as full copies. Spotlight
    /// skips it because its name ends in `.noindex`. Blocking.
    static func prepareRootBlocking(_ layout: StoreLayout) throws {
        if mkdir(layout.root, 0o700) != 0 && errno != EEXIST {
            throw Problem.system("mkdir", path: layout.root, errno: errno)
        }
        guard try isDirectoryBlocking(layout.root) else { throw Problem.notADirectory(layout.root) }
        if getxattr(layout.root, backupExclusionAttribute, nil, 0, 0, XATTR_NOFOLLOW) < 0 {
            guard errno == ENOATTR else { throw Problem.system("getxattr", path: layout.root, errno: errno) }
            var url = URL(fileURLWithPath: layout.root, isDirectory: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        }
    }

    // MARK: Writing a snapshot

    /// Creates the snapshot's `.partial` directory (and the store root and folder directory if
    /// needed). Step 2 of writing a snapshot: copies go inside it.
    public static func makePartialDirectory(_ pending: PendingSnapshot, in layout: StoreLayout) async throws -> String {
        try await perform {
            try prepareRootBlocking(layout)
            let folder = layout.folderDirectory(pending.folderUUID)
            if mkdir(folder, 0o700) != 0 && errno != EEXIST {
                throw Problem.system("mkdir", path: folder, errno: errno)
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
        try await perform { try publishBlocking(pending, in: layout) }
    }

    static func publishBlocking(_ pending: PendingSnapshot, in layout: StoreLayout) throws {
        let partial = layout.partialDirectory(pending)
        let final = layout.snapshotDirectory(pending)
        try barrier(partial)
        guard renamex_np(partial, final, UInt32(RENAME_EXCL)) == 0 else {
            throw Problem.system("rename", path: partial, errno: errno)
        }
        try barrier(layout.folderDirectory(pending.folderUUID))
    }

    static func barrier(_ path: String) throws {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw Problem.system("open", path: path, errno: errno) }
        defer { close(fd) }
        guard fcntl(fd, F_BARRIERFSYNC) == 0 else { throw Problem.system("F_BARRIERFSYNC", path: path, errno: errno) }
    }

    // MARK: Removing
    //
    // Copies keep their originals' flags, ACLs and modes, so a copy of a `uchg` file, of a file whose
    // ACL denies deletion, or of a read-only folder cannot simply be deleted. Removal therefore
    // unlocks what is in the way and retries. Every call works relative to a directory descriptor
    // opened one component at a time from the store root with `O_NOFOLLOW`, and every call on an
    // item takes "do not follow" (`setattrlistat` with `FSOPT_NOFOLLOW`, `fchmodat` with
    // `AT_SYMLINK_NOFOLLOW`, `unlinkat`): a stored symlink is changed and deleted as a link, and
    // what it points to (often the original in the watched folder) is never touched. (`lchflags`
    // and the `_link_np` ACL calls take a path resolved from `/`, which follows symlinks in the
    // directories above the item; `fchflagsat` only exists from macOS 27.)

    /// Removes a directory tree of ours in the store (an interrupted snapshot), given relative to the
    /// store root, unlocking whatever is locked. A path that does not exist is fine. Blocking.
    static func removeTreeBlocking(_ relativePath: String, in layout: StoreLayout) throws {
        let components = relativePath.split(separator: "/").map(String.init)
        guard let name = components.last, var parent = try StoreDirectory.openRoot(layout.root) else { return }
        for component in components.dropLast() {
            guard let next = try parent.openChild(component) else { return }
            parent = next
        }
        guard let info = try parent.status(of: name) else { return }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw Problem.notADirectory(layout.path(of: relativePath)) }
        try removeEntry(name, in: parent, info: info)
    }

    private static func removeEntry(_ name: String, in parent: StoreDirectory, info: stat) throws {
        if info.st_mode & S_IFMT == S_IFDIR, let directory = try parent.openChild(name) {
            for child in try directory.names() {
                guard let childInfo = try directory.status(of: child) else { continue }
                try removeEntry(child, in: directory, info: childInfo)
            }
        }
        let code = try parent.remove(name, isDirectory: info.st_mode & S_IFMT == S_IFDIR, relockParent: false)
        guard code == 0 || code == ENOENT else {
            throw Problem.system("unlinkat", path: parent.path + "/" + name, errno: code)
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
    /// directories above it that became empty, up to but not including the folder directory, and
    /// never one in `keep` (directories that are themselves copies an entry refers to). A directory
    /// the copy is deleted from keeps its own mode, flags and ACL afterwards. Blocking.
    static func removeCopyBlocking(_ storedPath: String, in layout: StoreLayout,
                                   keep: Set<String> = []) throws -> CopyRemoval {
        let components = storedPath.split(separator: "/").map(String.init)
        guard let name = components.last, let root = try StoreDirectory.openRoot(layout.root) else { return .alreadyGone }
        // directories[i] is the directory named by components[0..<i]; directories[0] is the root.
        var directories = [root]
        for component in components.dropLast() {
            let next: StoreDirectory?
            do { next = try directories.last!.openChild(component) } catch Problem.notADirectory {
                return .alreadyGone  // something else is in the way: not our copy, leave it
            }
            guard let next else {
                try removeEmptyDirectories(directories, components, keep: keep)
                return .alreadyGone
            }
            directories.append(next)
        }
        let parent = directories.last!
        guard let info = try parent.status(of: name) else {
            try removeEmptyDirectories(directories, components, keep: keep)
            return .alreadyGone
        }
        let isDirectory = info.st_mode & S_IFMT == S_IFDIR
        let code = try parent.remove(name, isDirectory: isDirectory, relockParent: true)
        switch code {
        case 0: break
        case ENOENT: return .alreadyGone
        case ENOTEMPTY where isDirectory, EEXIST where isDirectory: return .keptNonEmptyDirectory
        default: throw Problem.system("unlinkat", path: layout.path(of: storedPath), errno: code)
        }
        try removeEmptyDirectories(directories, components, keep: keep)
        return .removed
    }

    /// Removes now-empty directories between a copy and its folder directory: an emptied snapshot
    /// directory must not linger, or the startup check would report it as unrecognised.
    private static func removeEmptyDirectories(_ directories: [StoreDirectory], _ components: [String],
                                               keep: Set<String>) throws {
        // directories[i] (i >= 2) is a snapshot directory or a directory inside one.
        for index in stride(from: directories.count - 1, through: 2, by: -1) {
            if keep.contains(components[0..<index].joined(separator: "/")) { return }
            let code = try directories[index - 1].remove(components[index - 1], isDirectory: true, relockParent: true)
            guard code == 0 || code == ENOENT else { return }  // not empty (or not ours to remove): stop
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
        return readNames(stream)
    }

    static func readNames(_ stream: UnsafeMutablePointer<DIR>) -> [String] {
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

/// An open directory in the store, reached from the store root one component at a time without
/// following symlinks. Not Sendable: used inside one blocking work item.
final class StoreDirectory {
    let fd: Int32
    /// For error messages only; never used to reach the directory.
    let path: String

    private init(fd: Int32, path: String) {
        self.fd = fd
        self.path = path
    }

    deinit { close(fd) }

    /// The store root; nil if it does not exist.
    static func openRoot(_ path: String) throws -> StoreDirectory? {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            if errno == ENOTDIR || errno == ELOOP { throw StoreFiles.Problem.notADirectory(path) }
            throw StoreFiles.Problem.system("open", path: path, errno: errno)
        }
        return StoreDirectory(fd: fd, path: path)
    }

    /// A subdirectory; nil if it does not exist. A symlink or file there throws `notADirectory`.
    /// A directory we may not read (a copy of a locked folder) is unlocked first.
    func openChild(_ name: String) throws -> StoreDirectory? {
        var fd = openat(self.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 && (errno == EACCES || errno == EPERM) {
            try StoreUnlock.unlock(name, in: self.fd, path: path + "/" + name)
            fd = openat(self.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            if errno == ENOTDIR || errno == ELOOP { throw StoreFiles.Problem.notADirectory(path + "/" + name) }
            throw StoreFiles.Problem.system("openat", path: path + "/" + name, errno: errno)
        }
        return StoreDirectory(fd: fd, path: path + "/" + name)
    }

    /// `lstat` of a child; nil if it does not exist.
    func status(of name: String) throws -> stat? {
        var info = stat()
        if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info }
        if errno == ENOENT { return nil }
        throw StoreFiles.Problem.system("fstatat", path: path + "/" + name, errno: errno)
    }

    func names() throws -> [String] {
        let copy = dup(fd)
        guard copy >= 0, let stream = fdopendir(copy) else {
            let code = errno
            if copy >= 0 { close(copy) }
            throw StoreFiles.Problem.system("fdopendir", path: path, errno: code)
        }
        defer { closedir(stream) }
        return StoreFiles.readNames(stream)
    }

    /// Deletes a child (`rmdir` for a directory), unlocking it and this directory if that is what
    /// stands in the way. With `relockParent`, this directory gets its mode, flags and ACL back
    /// afterwards: it may itself be a copy an entry refers to. Returns 0 or the final `errno`.
    func remove(_ name: String, isDirectory: Bool, relockParent: Bool) throws -> Int32 {
        let flag = isDirectory ? AT_REMOVEDIR : 0
        if unlinkat(fd, name, flag) == 0 { return 0 }
        let first = errno
        guard first == EPERM || first == EACCES else { return first }
        let saved = relockParent ? try StoreUnlock.LockState(fd: fd, path: path) : nil
        try StoreUnlock.unlock(name, in: fd, path: path + "/" + name)
        try StoreUnlock.unlockDirectory(fd, path: path)
        let code = unlinkat(fd, name, flag) == 0 ? 0 : errno
        try saved?.restore(fd: fd, path: path)
        return code
    }
}

/// Clearing what stops the owner from deleting a store copy: the `uchg` and `uappnd` flags, ACL
/// entries (such as "deny delete"), and missing owner permissions on directories.
enum StoreUnlock {
    private static let lockFlags = UInt32(UF_IMMUTABLE | UF_APPEND)

    /// Unlocks the child `name` of the directory `parentFD` without opening it or following it.
    static func unlock(_ name: String, in parentFD: Int32, path: String) throws {
        var info = stat()
        guard fstatat(parentFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw StoreFiles.Problem.system("fstatat", path: path, errno: errno)
        }
        if info.st_flags & lockFlags != 0 {
            var flags = info.st_flags & ~lockFlags
            var request = attributes(common: ATTR_CMN_FLAGS)
            guard setattrlistat(parentFD, name, &request, &flags, MemoryLayout<UInt32>.size,
                                UInt32(FSOPT_NOFOLLOW)) == 0 else {
                throw StoreFiles.Problem.system("setattrlistat(flags)", path: path, errno: errno)
            }
        }
        var request = attributes(common: ATTR_CMN_EXTENDED_SECURITY)
        var noACL = noACLRequest
        guard setattrlistat(parentFD, name, &request, &noACL, noACLRequestSize, UInt32(FSOPT_NOFOLLOW)) == 0 else {
            throw StoreFiles.Problem.system("setattrlistat(acl)", path: path, errno: errno)
        }
        if info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o700 != 0o700 {
            guard fchmodat(parentFD, name, (info.st_mode & 0o7777) | 0o700, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw StoreFiles.Problem.system("fchmodat", path: path, errno: errno)
            }
        }
    }

    /// Removes the ACL of the child `name` of `parentFD`, without opening or following it.
    static func removeACL(_ name: String, in parentFD: Int32) -> Int32 {
        var request = attributes(common: ATTR_CMN_EXTENDED_SECURITY)
        var noACL = noACLRequest
        return setattrlistat(parentFD, name, &request, &noACL, noACLRequestSize, UInt32(FSOPT_NOFOLLOW)) == 0 ? 0 : errno
    }

    /// Unlocks an open directory, so entries can be deleted from it.
    static func unlockDirectory(_ fd: Int32, path: String) throws {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw StoreFiles.Problem.system("fstat", path: path, errno: errno) }
        if info.st_flags & lockFlags != 0, fchflags(fd, info.st_flags & ~lockFlags) != 0 {
            throw StoreFiles.Problem.system("fchflags", path: path, errno: errno)
        }
        var request = attributes(common: ATTR_CMN_EXTENDED_SECURITY)
        var noACL = noACLRequest
        guard fsetattrlist(fd, &request, &noACL, noACLRequestSize, 0) == 0 else {
            throw StoreFiles.Problem.system("fsetattrlist(acl)", path: path, errno: errno)
        }
        if info.st_mode & 0o700 != 0o700, fchmod(fd, (info.st_mode & 0o7777) | 0o700) != 0 {
            throw StoreFiles.Problem.system("fchmod", path: path, errno: errno)
        }
    }

    /// A directory's mode, flags and ACL, to put back after deleting something from it.
    struct LockState {
        var mode: mode_t
        var flags: UInt32
        var acl: acl_t?

        init(fd: Int32, path: String) throws {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw StoreFiles.Problem.system("fstat", path: path, errno: errno) }
            mode = info.st_mode & 0o7777
            flags = info.st_flags
            acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED)
            if acl == nil && errno != ENOENT {
                throw StoreFiles.Problem.system("acl_get_fd_np", path: path, errno: errno)
            }
        }

        func restore(fd: Int32, path: String) throws {
            defer { if let acl { acl_free(UnsafeMutableRawPointer(acl)) } }
            if let acl, acl_set_fd_np(fd, acl, ACL_TYPE_EXTENDED) != 0 {
                throw StoreFiles.Problem.system("acl_set_fd_np", path: path, errno: errno)
            }
            guard fchmod(fd, mode) == 0 else { throw StoreFiles.Problem.system("fchmod", path: path, errno: errno) }
            guard fchflags(fd, flags) == 0 else { throw StoreFiles.Problem.system("fchflags", path: path, errno: errno) }
        }
    }

    static func attributes(common: Int32) -> attrlist {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(bitPattern: common)
        return request
    }

    /// `setattrlist` data that removes an item's ACL: an `attrreference_t` pointing at the bytes
    /// after it, then a `kauth_filesec` with magic `KAUTH_FILESEC_MAGIC` (0x012cc16d), zero owner
    /// and group GUIDs (ignored: only the ACL is set) and the entry count `KAUTH_FILESEC_NOACL`
    /// (0xffffffff), which means "no ACL". `KAUTH_FILESEC_SIZE(0)` is 44 bytes. `<sys/kauth.h>` declares
    /// these only when `<sys/acl.h>` was included before it, which the Darwin module for Swift does
    /// not arrange, so the layout is spelled out here (a test removes a real ACL with it).
    private static var noACLRequest: (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32,
                                      UInt32, UInt32, UInt32, UInt32) {
        (8, 44, 0x012C_C16D, 0, 0, 0, 0, 0, 0, 0, 0, 0xFFFF_FFFF, 0)
    }

    private static let noACLRequestSize = 52
}
