import Darwin
import Foundation

/// Carries out a confirmed restore plan in the watched folder. Runs on the store queue, after the
/// "before restore" snapshot is recorded. Everything is relative to directory descriptors opened
/// from the folder with `O_NOFOLLOW`, using the exact names from the history.
///
/// Order: new folders (and items changing kind, swapped in under a temporary name) first, then files
/// and symlinks, then deletions, then folder metadata, then flags. Each file or symlink is cloned
/// from the store under a temporary name in its folder and renamed into place (atomic), so a path is
/// always either its old or its restored version, and an interrupted restore leaves extra items,
/// never missing ones.
struct RestoreExecutor {
    struct Job: Sendable {
        var folderPath: String
        var storeRoot: String
        var device: dev_t
        var rootInode: UInt64?
        var caseSensitive: Bool
        var actions: [RestoreAction]
        /// The history's newest entry of each path after the "before restore" capture, by key: what
        /// each item must still be when it is changed.
        var expected: [String: Entry]
        var unlock: Bool
        var restoreUUID: String
        /// In-scope folders that exist at the target time, by key: their dates are set back after
        /// their contents changed.
        var scopeFolders: [String: Entry]
        var hooks: StoreTestHooks
    }

    struct Result: Sendable {
        var restored: [String] = []
        var issues: [RestoreIssue] = []
    }

    private let job: Job
    private var result = Result()
    private var rootFD: Int32 = -1
    private var folderFDs: [String: Int32] = [:]
    private var storeFDs: [String: Int32] = [:]
    private var temporaryCount = 0
    /// Old items moved out of the way (by a kind change or a spelling change), deleted at the end:
    /// (folder, temporary name).
    private var leftovers: [(String, String)] = []
    /// Folders whose lock was cleared, with their flags before: put back at the end.
    private var unlockedFolders: [String: UInt32] = [:]
    /// Items whose recorded flags are set last.
    private var flagsToSet: [(String, UInt32)] = []
    /// Files whose recorded ACL is set last (cleared on the temporary clone so it can be renamed).
    private var aclsToSet: [(String, [UInt8])] = []
    private var failed: Set<String> = []
    private var steps = 0

    static func runBlocking(_ job: Job) throws -> Result {
        var executor = RestoreExecutor(job: job)
        return try StoreFiles.withoutMaterializing { try executor.run() }
    }

    private init(job: Job) {
        self.job = job
    }

    private mutating func run() throws -> Result {
        let (fd, _) = try RestoreDisk.openRoot(job.folderPath, device: job.device, rootInode: job.rootInode)
        rootFD = fd
        defer {
            close(rootFD)
            for fd in folderFDs.values { close(fd) }
            for fd in storeFDs.values { close(fd) }
        }
        let byDepth = job.actions.sorted { depth($0.path) < depth($1.path) }
        // 1. Folders: created (or swapped in for an item of another kind) shallowest first.
        for action in byDepth where action.target?.kind == .dir && action.kind != .metadata {
            attempt(action) { try $0.makeFolder(action) }
        }
        for action in byDepth where action.kind == .metadata {
            attempt(action) { try $0.respell(action) }
        }
        // 2. Files and symlinks.
        for action in job.actions where (action.kind == .create || action.kind == .replace) && action.target?.kind != .dir {
            attempt(action) { try $0.placeItem(action) }
        }
        // 3. Deletions: files and symlinks, then folders deepest first, then what was moved aside.
        let deletions = job.actions.filter { $0.kind == .delete && !$0.removedWithParent }
        for action in deletions where action.current?.kind != .dir {
            attempt(action) { try $0.delete(action) }
        }
        for action in deletions.filter({ $0.current?.kind == .dir }).sorted(by: { depth($0.path) > depth($1.path) }) {
            attempt(action) { try $0.delete(action) }
        }
        for (folder, name) in leftovers {
            do {
                try removeTree(name, in: try folderFD(folder), path: join(folder, name))
            } catch {
                result.issues.append(RestoreIssue(path: join(folder, name),
                                                  reason: "the old item could not be removed: \(error)"))
            }
        }
        for action in job.actions where action.removedWithParent
            && !failed.contains(where: { action.path.hasPrefix($0 + "/") }) {
            result.restored.append(action.path)
        }
        // 4. Folder metadata, deepest first, once their contents are final.
        try applyFolderMetadata()
        // 5. Flags last: a locked item cannot be renamed or filled.
        applyFlags()
        return result
    }

    // MARK: Steps

    private mutating func attempt(_ action: RestoreAction, _ body: (inout RestoreExecutor) throws -> Void) {
        if failed.contains(where: { action.path.hasPrefix($0 + "/") }) {
            failed.insert(action.path)
            result.issues.append(RestoreIssue(path: action.path, reason: "a folder above it was not restored"))
            return
        }
        do {
            if let code = job.hooks.restoreError?(action.path) { throw Failure.system("injected", code) }
            try body(&self)
            if action.kind != .delete || !action.removedWithParent { result.restored.append(action.path) }
            steps += 1
            job.hooks.afterRestoreStep?(steps)
            DurableSteps.passed("restore")
        } catch let failure as Failure {
            failed.insert(action.path)
            result.issues.append(RestoreIssue(path: action.path, reason: failure.description))
        } catch {
            failed.insert(action.path)
            result.issues.append(RestoreIssue(path: action.path, reason: String(describing: error)))
        }
    }

    /// A new folder, or a folder taking the place of a file or symlink (built empty under a
    /// temporary name, then swapped in: the path is never missing).
    private mutating func makeFolder(_ action: RestoreAction) throws {
        let (folder, name) = split(action.path)
        let parentFD = try folderFD(folder)
        try unlockParentIfNeeded(action, folder: folder, parentFD: parentFD)
        if let current = action.current {
            try checkUnchanged(action, current)
            try unlockItemIfNeeded(action, name: currentName(current), parentFD: parentFD)
            let temporary = nextTemporaryName()
            guard mkdirat(parentFD, temporary, 0o700) == 0 else { throw Failure.system("mkdirat", errno) }
            try swap(temporary, currentName(current), in: parentFD, folder: folder, newName: name)
        } else {
            guard mkdirat(parentFD, name, 0o700) == 0 else {
                throw errno == EEXIST ? Failure.appeared : Failure.system("mkdirat", errno)
            }
        }
        forget(action.path)
    }

    /// A folder that stays, with another name spelling at the target time: renamed in place.
    private mutating func respell(_ action: RestoreAction) throws {
        guard let current = action.current, Array(currentName(current).utf8) != Array(lastComponent(action.path).utf8) else { return }
        let (folder, name) = split(action.path)
        let parentFD = try folderFD(folder)
        try checkUnchanged(action, current)
        try unlockParentIfNeeded(action, folder: folder, parentFD: parentFD)
        guard renameat(parentFD, currentName(current), parentFD, name) == 0 else { throw Failure.system("renameat", errno) }
        forget(action.path)
    }

    /// A file or symlink: cloned from the store under a temporary name, then renamed into place.
    private mutating func placeItem(_ action: RestoreAction) throws {
        guard let target = action.target, let stored = target.storedPath else { throw Failure.noCopy }
        let (folder, name) = split(action.path)
        let parentFD = try folderFD(folder)
        let temporary = nextTemporaryName()
        let (storeFolder, storeName) = split(stored)
        let storeDirectory = try storeFD(storeFolder)
        let acl = target.kind == .symlink ? nil : try RestoreACL.read(storeName, in: storeDirectory)
        try unlockParentIfNeeded(action, folder: folder, parentFD: parentFD)
        guard clonefileat(storeDirectory, storeName, parentFD, temporary, UInt32(CLONE_NOFOLLOW)) == 0 else {
            throw Failure.system("clonefileat", errno)
        }
        DurableSteps.passed("restore-clone")
        do {
            try prepareClone(temporary, in: parentFD, like: target)
            if let current = action.current {
                try checkUnchanged(action, current)
                let existing = currentName(current)
                try unlockItemIfNeeded(action, name: existing, parentFD: parentFD)
                if current.kind == target.kind && Array(existing.utf8) == Array(name.utf8) {
                    guard renameat(parentFD, temporary, parentFD, name) == 0 else { throw Failure.system("renameat", errno) }
                } else {
                    // Another kind, or another spelling of the name (a plain rename would keep the
                    // old spelling): swap, then give the new item its exact name.
                    try swap(temporary, existing, in: parentFD, folder: folder, newName: name)
                }
            } else {
                guard renameatx_np(parentFD, temporary, parentFD, name, UInt32(RENAME_EXCL)) == 0 else {
                    throw errno == EEXIST ? Failure.appeared : Failure.system("renameatx_np", errno)
                }
            }
        } catch {
            _ = try? removeTree(temporary, in: parentFD, path: join(folder, temporary))
            throw error
        }
        if let acl { aclsToSet.append((action.path, acl)) }
        if let flags = target.bsdFlags, flags & UInt32(UF_SETTABLE) != 0 {
            flagsToSet.append((action.path, flags & UInt32(UF_SETTABLE)))
        }
    }

    private mutating func delete(_ action: RestoreAction) throws {
        guard let current = action.current else { return }
        let (folder, _) = split(current.path)
        let parentFD = try folderFD(folder)
        try checkUnchanged(action, current)
        try unlockParentIfNeeded(action, folder: folder, parentFD: parentFD)
        let name = currentName(current)
        try unlockItemIfNeeded(action, name: name, parentFD: parentFD)
        let isFolder = current.kind == .dir
        guard unlinkat(parentFD, name, isFolder ? AT_REMOVEDIR : 0) == 0 else {
            if isFolder && (errno == ENOTEMPTY || errno == EEXIST) { throw Failure.notEmpty }
            throw Failure.system("unlinkat", errno)
        }
        if isFolder { forget(current.path) }
    }

    // MARK: Metadata

    /// Gives the temporary clone the target's mode and dates, and clears its user flags so it can be
    /// renamed (they are set again last).
    private func prepareClone(_ name: String, in parentFD: Int32, like target: Entry) throws {
        var info = stat()
        guard fstatat(parentFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Failure.system("fstatat", errno) }
        if info.st_flags & UInt32(UF_SETTABLE) != 0 {
            var flags = info.st_flags & ~UInt32(UF_SETTABLE)
            var request = StoreUnlock.attributes(common: ATTR_CMN_FLAGS)
            guard setattrlistat(parentFD, name, &request, &flags, MemoryLayout<UInt32>.size, UInt32(FSOPT_NOFOLLOW)) == 0 else {
                throw Failure.system("setattrlistat(flags)", errno)
            }
        }
        if target.kind == .file, let mode = target.mode, UInt16(info.st_mode) & 0o7777 != mode & 0o7777 {
            guard fchmodat(parentFD, name, mode_t(mode & 0o7777), AT_SYMLINK_NOFOLLOW) == 0 else {
                throw Failure.system("fchmodat", errno)
            }
        }
        if let mtime = target.mtime, let btime = target.btime,
           FileTime(info.st_mtimespec) != mtime || FileTime(info.st_birthtimespec) != btime {
            var request = StoreUnlock.attributes(common: ATTR_CMN_CRTIME | ATTR_CMN_MODTIME)
            var times = (timespec(btime), timespec(mtime))
            guard setattrlistat(parentFD, name, &request, &times, MemoryLayout.size(ofValue: times),
                                UInt32(FSOPT_NOFOLLOW)) == 0 else {
                throw Failure.system("setattrlistat(dates)", errno)
            }
        }
    }

    /// Restored folders get their extended attributes and ACL (exactly the copy's, see
    /// `SystemExtendedAttributes`), mode and dates; folders whose contents
    /// changed get their dates back. Deepest first, so a parent's dates are set after its children.
    private mutating func applyFolderMetadata() throws {
        var folders: [String: (entry: Entry, full: Bool)] = [:]
        for action in job.actions where !failed.contains(action.path) {
            if let target = action.target, target.kind == .dir, action.kind != .delete {
                folders[key(action.path)] = (target, true)
            }
            let parentKey = key(parent(action.path))
            if folders[parentKey] == nil, let entry = job.scopeFolders[parentKey] {
                folders[parentKey] = (entry, false)
            }
        }
        for (_, item) in folders.sorted(by: { depth($0.value.entry.relativePath) > depth($1.value.entry.relativePath) }) {
            let path = item.entry.relativePath
            do {
                let fd = try folderFD(path)
                if item.full {
                    // A restored folder gets the flags it had then, whatever its lock is now.
                    var info = stat()
                    guard fstat(fd, &info) == 0 else { throw Failure.system("fstat", errno) }
                    let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
                    if info.st_flags & locks != 0 {
                        guard job.unlock else { throw Failure.system("fchflags", EPERM) }
                        guard fchflags(fd, info.st_flags & ~locks) == 0 else { throw Failure.system("fchflags", errno) }
                    }
                    flagsToSet.append((path, (item.entry.bsdFlags ?? 0) & UInt32(UF_SETTABLE)))
                    if let stored = item.entry.storedPath {
                        // Exactly the copy's extended attributes and ACL: what the folder did not
                        // have then is removed. System-maintained attributes are left as they are.
                        let source = try openStoreFolder(stored)
                        defer { close(source) }
                        try ItemMetadata.copyExtendedAttributes(from: source, to: fd)
                        let wanted = try RestoreACL.read(source)
                        if try RestoreACL.entries(of: wanted) != RestoreACL.entries(of: try RestoreACL.read(fd)) {
                            try RestoreACL.write(try RestoreACL.entries(of: wanted) == nil ? nil : wanted, to: fd)
                        }
                    }
                    if let mode = item.entry.mode, fchmod(fd, mode_t(mode & 0o7777)) != 0 {
                        throw Failure.system("fchmod", errno)
                    }
                }
                guard let mtime = item.entry.mtime, let btime = item.entry.btime else { continue }
                var request = StoreUnlock.attributes(common: ATTR_CMN_CRTIME | ATTR_CMN_MODTIME)
                var times = (timespec(btime), timespec(mtime))
                guard fsetattrlist(fd, &request, &times, MemoryLayout.size(ofValue: times), 0) == 0 else {
                    throw Failure.system("fsetattrlist(dates)", errno)
                }
            } catch {
                result.issues.append(RestoreIssue(path: path, reason: "its folder metadata could not be set: \(error)"))
            }
        }
    }

    private mutating func applyFlags() {
        for (path, acl) in aclsToSet where !failed.contains(path) {
            let (folder, name) = split(path)
            do {
                try RestoreACL.write(acl, to: name, in: try folderFD(folder))
            } catch {
                result.issues.append(RestoreIssue(path: path, reason: "its ACL could not be set back: \(error)"))
            }
        }
        var flagged = Set<String>()
        for (path, flags) in flagsToSet where !failed.contains(path) {
            flagged.insert(key(path))
            let (folder, name) = split(path)
            var value = flags
            var request = StoreUnlock.attributes(common: ATTR_CMN_FLAGS)
            if (try? folderFD(folder)).map({ setattrlistat($0, name, &request, &value, MemoryLayout<UInt32>.size,
                                                           UInt32(FSOPT_NOFOLLOW)) }) != 0 {
                result.issues.append(RestoreIssue(path: path, reason: "its flags could not be set back"))
            }
        }
        for (folder, flags) in unlockedFolders where !flagged.contains(key(folder)) {
            if (try? folderFD(folder)).map({ fchflags($0, flags) }) != 0 {
                result.issues.append(RestoreIssue(path: folder.isEmpty ? "." : folder,
                                                  reason: "its lock could not be put back"))
            }
        }
    }

    // MARK: Checks and locks

    /// The item must still be what the "before restore" snapshot saved.
    private mutating func checkUnchanged(_ action: RestoreAction, _ current: RestoreCurrentItem) throws {
        let (folder, _) = split(current.path)
        var info = stat()
        guard fstatat(try folderFD(folder), currentName(current), &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw errno == ENOENT ? Failure.changed : Failure.system("fstatat", errno)
        }
        let now = RestoreCurrentItem(path: current.path, info, kind: current.kind)
        if current.kind == .dir {
            // The restore's own changes inside a folder change its dates and its lock (when unlocking
            // was confirmed); what is in it is checked item by item.
            let ownLocks = job.unlock ? UInt32(UF_IMMUTABLE | UF_APPEND) : 0
            guard info.st_mode & S_IFMT == S_IFDIR, now.inode == current.inode, now.mode == current.mode,
                  now.flags & ~ownLocks == current.flags & ~ownLocks else {
                throw Failure.changed
            }
            return
        }
        guard now.inode == current.inode, now.mtime == current.mtime, now.ctime == current.ctime,
              now.size == current.size, now.mode == current.mode, now.flags == current.flags,
              let saved = job.expected[key(current.path)], now.matches(saved) else {
            throw Failure.changed
        }
    }

    private mutating func unlockParentIfNeeded(_ action: RestoreAction, folder: String, parentFD: Int32) throws {
        guard action.locked, job.unlock, unlockedFolders[folder] == nil else { return }
        var info = stat()
        guard fstat(parentFD, &info) == 0 else { throw Failure.system("fstat", errno) }
        let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
        guard info.st_flags & locks != 0 else { return }
        guard fchflags(parentFD, info.st_flags & ~locks) == 0 else { throw Failure.system("fchflags", errno) }
        unlockedFolders[folder] = info.st_flags
    }

    /// Clears the item's `uchg`/`uappnd` and, if its ACL denies deleting it, the ACL: it was saved in
    /// the "before restore" snapshot, and the item is replaced or deleted next.
    private func unlockItemIfNeeded(_ action: RestoreAction, name: String, parentFD: Int32) throws {
        guard action.locked, job.unlock else { return }
        if action.current?.deniesDelete == true {
            let code = StoreUnlock.removeACL(name, in: parentFD)
            guard code == 0 else { throw Failure.system("setattrlistat(acl)", code) }
        }
        var info = stat()
        guard fstatat(parentFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Failure.system("fstatat", errno) }
        let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
        guard info.st_flags & locks != 0 else { return }
        var flags = info.st_flags & ~locks
        var request = StoreUnlock.attributes(common: ATTR_CMN_FLAGS)
        guard setattrlistat(parentFD, name, &request, &flags, MemoryLayout<UInt32>.size, UInt32(FSOPT_NOFOLLOW)) == 0 else {
            throw Failure.system("setattrlistat(flags)", errno)
        }
    }

    // MARK: Files

    /// Swaps a new item in for `existing`, gives it the name `newName` (another spelling of the same
    /// name, or the same), and keeps the old item, now under the temporary name, for deletion.
    private mutating func swap(_ temporary: String, _ existing: String, in parentFD: Int32, folder: String,
                               newName: String) throws {
        guard renameatx_np(parentFD, temporary, parentFD, existing, UInt32(RENAME_SWAP)) == 0 else {
            throw Failure.system("renameatx_np(swap)", errno)
        }
        leftovers.append((folder, temporary))
        forget(join(folder, existing))
        if Array(existing.utf8) != Array(newName.utf8), renameat(parentFD, existing, parentFD, newName) != 0 {
            throw Failure.system("renameat", errno)
        }
    }

    /// Deletes a temporary item (and everything in it): it holds nothing but the restore's own
    /// clones or old items the "before restore" snapshot saved.
    private func removeTree(_ name: String, in parentFD: Int32, path: String) throws {
        try Self.removeTreeBlocking(name, in: parentFD, path: path)
    }

    static func removeTreeBlocking(_ name: String, in parentFD: Int32, path: String) throws {
        var info = stat()
        guard fstatat(parentFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return }
            throw Failure.system("fstatat", errno)
        }
        let isFolder = info.st_mode & S_IFMT == S_IFDIR
        if info.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND) != 0 || (isFolder && info.st_mode & 0o700 != 0o700) {
            try StoreUnlock.unlock(name, in: parentFD, path: path)
        }
        if isFolder {
            let fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw Failure.system("openat", errno) }
            defer { close(fd) }
            let copy = dup(fd)
            guard copy >= 0, let stream = fdopendir(copy) else { throw Failure.system("fdopendir", errno) }
            let names = StoreFiles.readNames(stream)
            closedir(stream)
            for child in names { try removeTreeBlocking(child, in: fd, path: path + "/" + child) }
        }
        if unlinkat(parentFD, name, isFolder ? AT_REMOVEDIR : 0) != 0 {
            // A "deny delete" ACL (kept from the store copy, or on an old item moved aside).
            guard errno == EPERM || errno == EACCES else { throw Failure.system("unlinkat", errno) }
            let code = StoreUnlock.removeACL(name, in: parentFD)
            guard code == 0 else { throw Failure.system("setattrlistat(acl)", code) }
            guard unlinkat(parentFD, name, isFolder ? AT_REMOVEDIR : 0) == 0 else { throw Failure.system("unlinkat", errno) }
        }
    }

    private mutating func nextTemporaryName() -> String {
        temporaryCount += 1
        return Self.temporaryPrefix(job.restoreUUID) + String(temporaryCount)
    }

    static func temporaryPrefix(_ restoreUUID: String) -> String {
        IgnoreRules.restoreTemporaryPrefix + restoreUUID + "-"
    }

    // MARK: Descriptors

    /// The folder at `path` in the watched folder, opened one component at a time without following
    /// symlinks.
    private mutating func folderFD(_ path: String) throws -> Int32 {
        if path.isEmpty { return rootFD }
        if let fd = folderFDs[path] { return fd }
        let (folder, name) = split(path)
        let parentFD = try folderFD(folder)
        let fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOTDIR || errno == ELOOP { throw Failure.notAFolder(path) }
            throw Failure.system("openat \(path)", errno)
        }
        folderFDs[path] = fd
        return fd
    }

    /// Forgets open descriptors at and below a path that was just replaced or renamed.
    private mutating func forget(_ path: String) {
        for (open, fd) in folderFDs where open == path || open.hasPrefix(path + "/") {
            close(fd)
            folderFDs[open] = nil
        }
    }

    private mutating func storeFD(_ path: String) throws -> Int32 {
        if let fd = storeFDs[path] { return fd }
        var fd = open(job.storeRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.system("open store", errno) }
        for component in path.split(separator: "/") {
            let child = openat(fd, String(component), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let code = errno
            close(fd)
            guard child >= 0 else { throw Failure.system("openat store \(path)", code) }
            fd = child
        }
        storeFDs[path] = fd
        return fd
    }

    private mutating func openStoreFolder(_ stored: String) throws -> Int32 {
        let (folder, name) = split(stored)
        let fd = openat(try storeFD(folder), name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.system("openat store", errno) }
        return fd
    }

    // MARK: Paths

    private func split(_ path: String) -> (String, String) {
        guard let slash = path.lastIndex(of: "/") else { return ("", path) }
        return (String(path[..<slash]), String(path[path.index(after: slash)...]))
    }

    private func parent(_ path: String) -> String { split(path).0 }
    private func lastComponent(_ path: String) -> String { split(path).1 }
    private func currentName(_ current: RestoreCurrentItem) -> String { lastComponent(current.path) }
    private func depth(_ path: String) -> Int { path.utf8.count(where: { $0 == UInt8(ascii: "/") }) }
    private func join(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : folder + "/" + name }
    private func key(_ path: String) -> String {
        path.isEmpty ? "" : (try? PathKey.key(for: path, caseSensitive: job.caseSensitive)) ?? path
    }

    enum Failure: Error, CustomStringConvertible {
        case system(String, Int32)
        case changed
        case appeared
        case notEmpty
        case noCopy
        case notAFolder(String)

        var description: String {
            switch self {
            case .system(let call, let code): "\(call) failed: \(String(cString: strerror(code)))"
            case .changed: "it changed during the restore; its newer version was kept"
            case .appeared: "something new appeared at this path during the restore; it was kept"
            case .notEmpty: "the folder holds items the restore keeps, so it was kept"
            case .noCopy: "no copy of it exists"
            case .notAFolder(let path): "\(path) is no longer a folder (a symlink or file is there)"
            }
        }
    }
}

extension timespec {
    init(_ time: FileTime) {
        self.init(tv_sec: Int(time.seconds), tv_nsec: Int(time.nanoseconds))
    }
}
