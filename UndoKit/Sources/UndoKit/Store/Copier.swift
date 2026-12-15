import Darwin
import Foundation
import os

/// Hooks for tests only (`package`: not visible to the app's targets): simulate clone failures and
/// dataless files, and stop at chosen points to kill the process there.
package struct StoreTestHooks: Sendable {
    /// An `errno` to report instead of calling `clonefileat` for the path, or nil to clone.
    package var cloneError: (@Sendable (_ relativePath: String) -> Int32?)?
    /// Whether to treat the path as an iCloud dataless file (real ones need a File Provider).
    package var isDataless: (@Sendable (_ relativePath: String) -> Bool)?
    /// Called on the store queue after each file or symlink is cloned, with the count so far.
    package var afterCopy: (@Sendable (_ copied: Int) -> Void)?
    /// Called on the store queue after the snapshot directory was published, before it is recorded.
    package var afterPublish: (@Sendable () -> Void)?
    /// Restore: called once the "before restore" snapshot is recorded, before any file is changed.
    package var afterBeforeSnapshot: (@Sendable () -> Void)?
    /// Restore: called on the store queue after each change to the folder, with the count so far.
    package var afterRestoreStep: (@Sendable (_ steps: Int) -> Void)?
    /// Restore: an `errno` to fail the change to a path with, instead of making it.
    package var restoreError: (@Sendable (_ relativePath: String) -> Int32?)?
    /// Restore: called after every change, before the "restore" snapshot is recorded.
    package var beforeRestoreRecord: (@Sendable () -> Void)?
    /// Cleanup: called once old history is pruned, before any copy is deleted.
    package var afterPrune: (@Sendable () -> Void)?

    package init(cloneError: (@Sendable (String) -> Int32?)? = nil, isDataless: (@Sendable (String) -> Bool)? = nil,
                 afterCopy: (@Sendable (Int) -> Void)? = nil, afterPublish: (@Sendable () -> Void)? = nil,
                 afterBeforeSnapshot: (@Sendable () -> Void)? = nil,
                 afterRestoreStep: (@Sendable (Int) -> Void)? = nil,
                 restoreError: (@Sendable (String) -> Int32?)? = nil,
                 beforeRestoreRecord: (@Sendable () -> Void)? = nil) {
        self.cloneError = cloneError
        self.isDataless = isDataless
        self.afterCopy = afterCopy
        self.afterPublish = afterPublish
        self.afterBeforeSnapshot = afterBeforeSnapshot
        self.afterRestoreStep = afterRestoreStep
        self.restoreError = restoreError
        self.beforeRestoreRecord = beforeRestoreRecord
    }

    /// Hooks with only `afterPrune` set.
    package init(afterPrune: @escaping @Sendable () -> Void) {
        self.init()
        self.afterPrune = afterPrune
    }
}

/// Which part of a folder a capture looks at.
enum CaptureScope: Sendable {
    /// The whole folder; paths the history has that are gone are recorded as deleted.
    case everything
    /// These relative paths and everything below them (no path below another in the list); paths
    /// the history has there that are gone are recorded as deleted.
    case paths([String])
    /// Paths that `previous` ignored and the new rules include, after an ignore-rule change. Nothing
    /// is recorded as deleted.
    case newlyIncluded(previous: IgnoreRules)
}

/// Set from another thread to stop a running copy between directories.
final class CancelFlag: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)
    func set() { state.withLock { $0 = true } }
    var isSet: Bool { state.withLock { $0 } }
}

struct CopyJob: Sendable {
    var folderPath: String
    /// The store's device: the folder must still be on it.
    var device: dev_t
    var rules: IgnoreRules
    var scope: CaptureScope
    /// The history's newest entry for each path in scope, by path key.
    var current: [String: Entry]
    /// Directories never walked into: the engine's own data.
    var excluded: Set<FileIdentity>
    /// Path keys left alone, each with everything below it: never copied, never recorded as deleted,
    /// their history kept as is (a checkpoint holds paths changed after its marker).
    var held: Set<String> = []
    var partialDirectory: String
    /// `<folder uuid>/<snapshot uuid>`: stored paths are this plus `/` and the relative path.
    var storedPrefix: String
    var hooks: StoreTestHooks
    var cancel: CancelFlag
    /// Counts copied files for a caller showing progress (a baseline from `watch`).
    var progress: CopyProgress? = nil
}

/// What a copy found, besides the entries it made.
struct CopyOutcome: Sendable {
    var entries: [EntryDraft] = []
    var copied = 0
    var directories = 0
    var unchanged = 0
    var deletionsRecorded = 0
    /// Renames found (pairs of a deleted entry with `movedTo` and a new one with `movedFrom`).
    var renames = 0
    var dataless: [String] = []
    var unreadable: [String] = []
    var skippedSpecial: [String] = []
    var nestedMounts: [String] = []
    var skippedEngineData: [String] = []
    var metadataNotPreserved: [String] = []
    /// Folders above requested paths that were gone during the walk (renamed or moved away, or
    /// deleted): their paths' deletions were not recorded, since the folder's new place is
    /// outside this capture. `existing` is the deepest folder above it that was still there.
    var vanished: [VanishedFolder] = []
}

struct VanishedFolder: Sendable, Hashable {
    /// Path key of the folder that was gone.
    var key: String
    /// Path (as on disk) of the deepest folder above it that was there; "" is the watched folder.
    var existing: String
}

/// Copies part of a watched folder into a snapshot's `.partial` directory and describes it as entries.
/// One instance per copy, run on the store queue (blocking).
///
/// The watched folder is only read: directories are opened read-only with `O_NOFOLLOW`, names are
/// looked up relative to their directory's descriptor (`fstatat`, `clonefileat`), so a directory
/// replaced by a symlink during the walk is never followed, and long paths are no problem.
/// - Files and symlinks are cloned with `CLONE_NOFOLLOW | CLONE_ACL`, which keeps the mode, flags,
///   modification and creation dates, extended attributes and ACL (without `CLONE_ACL` the ACL is
///   lost). `EXDEV` and `ENOTSUP` stop the copy with an error: a copy is a clone or nothing. On other
///   clone errors `copyfile` with `COPYFILE_CLONE_FORCE` (clone or fail) is tried, and its dates are
///   checked and set.
/// - Directories are created, filled, and only then given their extended attributes, ACL, mode,
///   dates and flags, deepest first: a read-only or `uchg` directory could not be filled afterwards,
///   and adding entries changes a directory's modification date.
/// - Ignored items are never opened or copied. iCloud dataless items (`SF_DATALESS`) are recorded
///   with issue `dataless` and never opened, cloned or walked into: that would download them.
///   Unreadable items are recorded with issue `unreadable`. FIFOs, sockets and devices are skipped.
///   Mount points inside the folder and the engine's own data are not walked into.
/// - An item unchanged since its newest entry (same kind, inode, size, mode, flags, modification and
///   change times) is not copied again.
/// - Paths given to `capture(paths:)` are looked up with the names as they are on disk
///   (`ATTR_CMN_NAME`), so an entry never takes another case or Unicode form of its name from the
///   caller (after a case-only rename, the old spelling still finds the file).
/// - Renames are found by inode within one capture: a path whose item is gone and a newly seen path
///   holding the same item (same inode, kind and creation date) are recorded as a rename (`movedTo`
///   on the deleted entry, `movedFrom` on the new one). The new path always gets its own clone: a
///   rename changes the item's change time, so a copy made before it cannot be shown to still match.
final class Copier {
    private let job: CopyJob
    private var outcome = CopyOutcome()
    /// Path keys found on disk.
    private var seen = Set<String>()
    /// Path keys of directories whose contents were not read; the history below them is kept as is.
    private var notDescended = Set<String>()

    init(_ job: CopyJob) {
        self.job = job
        notDescended = job.held  // the history at and below a held path is kept as is
    }

    static func runBlocking(_ job: CopyJob) throws -> CopyOutcome {
        try Copier(job).run()
    }

    private func run() throws -> CopyOutcome {
        let rootFD = open(job.folderPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard rootFD >= 0 else {
            if errno == ENOENT || errno == ENOTDIR { throw SnapshotStore.Problem.folderMissing(job.folderPath) }
            throw StoreFiles.Problem.system("open", path: job.folderPath, errno: errno)
        }
        defer { close(rootFD) }
        var rootInfo = stat()
        guard fstat(rootFD, &rootInfo) == 0 else {
            throw StoreFiles.Problem.system("fstat", path: job.folderPath, errno: errno)
        }
        // A folder no longer on the store's volume (or an unmounted one, leaving an empty mount
        // point) is never taken for a folder whose contents were deleted.
        guard rootInfo.st_dev == job.device else { throw SnapshotStore.Problem.folderNotOnStoreVolume(job.folderPath) }

        let partialFD = open(job.partialDirectory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard partialFD >= 0 else { throw StoreFiles.Problem.system("open", path: job.partialDirectory, errno: errno) }
        let destination = Destination(rootFD: partialFD)

        switch job.scope {
        case .everything:
            try walk(rootFD, relativePath: "", keys: [], destination: destination, record: true)
            recordDeletions(under: nil)
        case .newlyIncluded:
            try walk(rootFD, relativePath: "", keys: [], destination: destination, record: false)
        case .paths(let roots):
            for root in roots { try capture(root, from: rootFD, destination: destination) }
        }
        pairRenames()
        return outcome
    }

    /// Marks deletions and new paths holding the same item as renames. A path counts as new when the
    /// history's newest entry for it is missing, deleted, or of another item. Inode numbers are not
    /// reused on APFS while the item exists; the kind and creation date must match as well.
    private func pairRenames() {
        struct Item: Hashable {
            var inode: UInt64
            var kind: EntryKind
            var btimeSeconds: Int64?
            var btimeNanoseconds: Int64?
            init(_ inode: UInt64, _ kind: EntryKind, _ btime: FileTime?) {
                self.inode = inode
                self.kind = kind
                btimeSeconds = btime.map { Int64($0.seconds) }
                btimeNanoseconds = btime.map { Int64($0.nanoseconds) }
            }
        }
        var newPaths: [Item: Int] = [:]
        var ambiguous = Set<Item>()
        for (index, draft) in outcome.entries.enumerated() where draft.kind != .deleted {
            guard let inode = draft.inode else { continue }
            let key = (try? PathKey.key(for: draft.relativePath, caseSensitive: job.rules.caseSensitive)) ?? ""
            if let previous = job.current[key], previous.kind != .deleted, previous.inode == inode { continue }
            let item = Item(inode, draft.kind, draft.btime)
            if newPaths.updateValue(index, forKey: item) != nil { ambiguous.insert(item) }  // hard links
        }
        for (index, draft) in outcome.entries.enumerated() where draft.kind == .deleted {
            let key = (try? PathKey.key(for: draft.relativePath, caseSensitive: job.rules.caseSensitive)) ?? ""
            guard let old = job.current[key], old.kind != .deleted, let inode = old.inode else { continue }
            let item = Item(inode, old.kind, old.btime)
            guard !ambiguous.contains(item), let target = newPaths.removeValue(forKey: item) else { continue }
            outcome.entries[index].movedTo = outcome.entries[target].relativePath
            outcome.entries[target].movedFrom = draft.relativePath
            outcome.renames += 1
        }
    }

    // MARK: Walking

    private func walk(_ directoryFD: Int32, relativePath: String, keys: [String], destination: Destination,
                      record: Bool) throws {
        if job.cancel.isSet { throw CancellationError() }
        let names = try directoryNames(directoryFD, path: relativePath)
        for name in names.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
            let path = relativePath.isEmpty ? name : relativePath + "/" + name
            let key = PathKey.componentKey(Substring(name), caseSensitive: job.rules.caseSensitive)
            try visit(name, in: directoryFD, path: path, keys: keys + [key], destination: destination,
                      recordAll: record)
        }
    }

    /// Looks at one item and copies or records it. `recordAll` is false only while looking for newly
    /// included paths outside them.
    private func visit(_ name: String, in directoryFD: Int32, path: String, keys: [String],
                       destination: Destination, recordAll: Bool) throws {
        let key = keys.joined(separator: "/")
        if job.held.contains(key) { return }
        var info = stat()
        guard fstatat(directoryFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            switch errno {
            case ENOENT: return  // gone since the directory was read
            case EACCES, EPERM:
                outcome.unreadable.append(path)
                notDescended.insert(key)
                return
            default: throw StoreFiles.Problem.system("fstatat", path: path, errno: errno)
            }
        }
        let type = info.st_mode & S_IFMT
        let isDirectory = type == S_IFDIR
        if job.rules.matches(keys: keys[...], isDirectory: isDirectory) { return }
        if isDirectory && job.excluded.contains(FileIdentity(info)) {
            outcome.skippedEngineData.append(path)
            notDescended.insert(key)
            return
        }
        if info.st_dev != job.device {
            outcome.nestedMounts.append(path)
            notDescended.insert(key)
            return
        }
        let kind: EntryKind
        switch type {
        case S_IFREG: kind = .file
        case S_IFLNK: kind = .symlink
        case S_IFDIR: kind = .dir
        default:
            // Not something a restore could bring back; if the history had a file here, it is gone.
            outcome.skippedSpecial.append(path)
            return
        }
        seen.insert(key)

        var record = recordAll
        if case .newlyIncluded(let previous) = job.scope, !record {
            record = previous.matches(keys: keys[...], isDirectory: isDirectory)
        }

        if isDataless(info, path) {
            outcome.dataless.append(path)
            if isDirectory { notDescended.insert(key) }
            if record && !unchanged(key, info, kind, issue: .dataless) {
                outcome.entries.append(draft(path, kind, info, storedPath: nil, issue: .dataless))
            }
            return
        }

        let isUnchanged = record && unchanged(key, info, kind, issue: nil)
        if isUnchanged { outcome.unchanged += 1 }
        let copy = record && !isUnchanged

        guard isDirectory else {
            if copy { try copyItem(name, in: directoryFD, path: path, key: key, info: info, kind: kind, destination: destination) }
            return
        }

        let childFD = openat(directoryFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard childFD >= 0 else {
            switch errno {
            case ENOENT, ENOTDIR, ELOOP:
                seen.remove(key)  // replaced or gone since it was looked at
            case EACCES, EPERM:
                outcome.unreadable.append(path)
                notDescended.insert(key)
                if record && !unchanged(key, info, kind, issue: .unreadable) {
                    outcome.entries.append(draft(path, .dir, info, storedPath: nil, issue: .unreadable))
                }
            default:
                throw StoreFiles.Problem.system("openat", path: path, errno: errno)
            }
            return
        }
        defer { close(childFD) }
        var opened = stat()
        guard fstat(childFD, &opened) == 0, FileIdentity(opened) == FileIdentity(info) else {
            seen.remove(key)  // replaced between the lookup and the open
            return
        }
        let child = Destination(parent: destination, name: name)
        if copy { _ = try child.open() }
        try walk(childFD, relativePath: path, keys: keys, destination: child, record: record)
        if copy {
            let preserved = try applyDirectoryMetadata(from: childFD, info, to: try child.open(), path: path)
            if !preserved { outcome.metadataNotPreserved.append(path) }
            outcome.entries.append(draft(path, .dir, info, storedPath: storedPath(path),
                                         issue: preserved ? nil : .metadataNotPreserved))
            outcome.directories += 1
            DurableSteps.passed("copy")
        }
    }

    /// Captures one path given to `capture(paths:)`: walks down to it without following symlinks,
    /// then copies it (and everything below it) and records what the history has there that is gone.
    private func capture(_ path: String, from rootFD: Int32, destination rootDestination: Destination) throws {
        let components = try PathKey.components(of: path).map(String.init)
        let rootKey = try PathKey.key(for: path, caseSensitive: job.rules.caseSensitive)
        var keys: [String] = []
        var directoryFD = dup(rootFD)
        guard directoryFD >= 0 else { throw StoreFiles.Problem.system("dup", path: path, errno: errno) }
        defer { close(directoryFD) }
        var destination = rootDestination
        var parentPath = ""
        for given in components.dropLast() {
            keys.append(PathKey.componentKey(Substring(given), caseSensitive: job.rules.caseSensitive))
            if job.held.contains(keys.joined(separator: "/")) { return }  // held with everything below it
            guard let component = try Self.nameOnDisk(given, in: directoryFD, path: path) else {
                vanished(keys, below: parentPath)  // gone
                return
            }
            parentPath = parentPath.isEmpty ? component : parentPath + "/" + component
            var info = stat()
            guard fstatat(directoryFD, component, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                guard errno == ENOENT || errno == ENOTDIR else { return }  // cannot tell: change nothing
                vanished(keys, below: parentPath)
                return
            }
            guard info.st_mode & S_IFMT == S_IFDIR else {
                vanished(keys, below: parentPath)  // a file or symlink now: the folder is elsewhere or gone
                return
            }
            if job.rules.matches(keys: keys[...], isDirectory: true) || job.excluded.contains(FileIdentity(info))
                || info.st_dev != job.device || isDataless(info, parentPath) {
                return
            }
            let next = openat(directoryFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else {
                if errno == ENOENT || errno == ENOTDIR || errno == ELOOP { vanished(keys, below: parentPath) }
                return
            }
            close(directoryFD)
            directoryFD = next
            destination = Destination(parent: destination, name: component)
        }
        keys.append(PathKey.componentKey(Substring(components.last!), caseSensitive: job.rules.caseSensitive))
        if let name = try Self.nameOnDisk(components.last!, in: directoryFD, path: path) {
            let exactPath = parentPath.isEmpty ? name : parentPath + "/" + name
            try visit(name, in: directoryFD, path: exactPath, keys: keys, destination: destination, recordAll: true)
        }
        recordDeletions(under: rootKey)
    }

    /// A folder above a requested path is gone. Its paths are not recorded as deleted here: it may
    /// have been renamed or moved, and its new name is not in this capture, so the deletions could
    /// not be paired with it as renames. The store captures again with a wider scope.
    private func vanished(_ keys: [String], below existing: String) {
        outcome.vanished.append(VanishedFolder(key: keys.joined(separator: "/"), existing: existing))
    }

    /// The name of the item `name` finds in the directory, as it is on disk: the volume may find it
    /// under another case or Unicode form. Nil if there is no such item. Never follows a symlink.
    static func nameOnDisk(_ name: String, in directoryFD: Int32, path: String) throws -> String? {
        var request = StoreUnlock.attributes(common: ATTR_CMN_NAME)
        // Length, attribute reference, then the name: at most 255 UTF-16 units, up to 3 bytes each.
        var buffer = [UInt8](repeating: 0, count: 4 + MemoryLayout<attrreference_t>.size + 1024)
        guard getattrlistat(directoryFD, name, &request, &buffer, buffer.count, UInt(FSOPT_NOFOLLOW)) == 0 else {
            switch errno {
            case ENOENT, ENOTDIR: return nil
            default: throw StoreFiles.Problem.system("getattrlistat", path: path, errno: errno)
            }
        }
        // Read from raw bytes: the reply is packed (the reference starts at offset 4).
        return buffer.withUnsafeBytes { raw -> String? in
            let reference = raw.loadUnaligned(fromByteOffset: 4, as: attrreference_t.self)
            let start = 4 + Int(reference.attr_dataoffset)
            let end = start + Int(reference.attr_length) - 1  // without the terminating NUL
            guard reference.attr_length > 1, end <= raw.count else { return nil }
            return String(decoding: raw[start..<end], as: UTF8.self)
        }
    }

    /// Records a `deleted` entry for each path the history has (at or below `rootKey`, or anywhere)
    /// that was not found, unless it lies where the walk could not look, or is ignored now: changing
    /// the ignore rules never records deletions.
    private func recordDeletions(under rootKey: String?) {
        for index in candidates(under: rootKey) {
            let (key, entry) = sortedCurrent[index]
            guard entry.kind != .deleted, !seen.contains(key) else { continue }
            if let rootKey, key != rootKey, !key.hasPrefix(rootKey + "/") { continue }
            if isBelowNotDescended(key) { continue }
            if (try? job.rules.isIgnored(entry.relativePath, isDirectory: entry.kind == .dir)) != false { continue }
            outcome.entries.append(EntryDraft(relativePath: entry.relativePath, kind: .deleted))
            outcome.deletionsRecorded += 1
            seen.insert(key)  // recorded once, even if a later root covers it again
        }
    }

    /// `job.current` in byte order of the keys, sorted once: a capture of thousands of paths looks
    /// at each one's range instead of sorting the whole history per path (that took over a minute
    /// for 3,000 paths).
    private lazy var sortedCurrent: [(key: String, entry: Entry)] =
        job.current.map { ($0.key, $0.value) }.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }

    /// Positions in `sortedCurrent` that may be `rootKey` or below it: from `rootKey` up to, not
    /// including, `rootKey` followed by "0" (the byte after "/"). Names such as "a-b" or "a.txt" also
    /// fall in that range for "a"; the caller checks the prefix.
    private func candidates(under rootKey: String?) -> Range<Int> {
        guard let rootKey else { return sortedCurrent.indices }
        return firstIndex(notBefore: rootKey)..<firstIndex(notBefore: rootKey + "0")
    }

    private func firstIndex(notBefore key: String) -> Int {
        var low = 0, high = sortedCurrent.count
        while low < high {
            let middle = (low + high) / 2
            if sortedCurrent[middle].key.utf8.lexicographicallyPrecedes(key.utf8) { low = middle + 1 } else { high = middle }
        }
        return low
    }

    private func isBelowNotDescended(_ key: String) -> Bool {
        var prefix = ""
        for component in key.split(separator: "/") {
            prefix = prefix.isEmpty ? String(component) : prefix + "/" + component
            if notDescended.contains(prefix) { return true }
        }
        return false
    }

    // MARK: Copying

    private func copyItem(_ name: String, in directoryFD: Int32, path: String, key: String, info: stat,
                          kind: EntryKind, destination: Destination) throws {
        let destinationFD = try destination.open()
        var code: Int32 = 0
        if let injected = job.hooks.cloneError?(path) {
            code = injected
        } else if clonefileat(directoryFD, name, destinationFD, name, UInt32(CLONE_NOFOLLOW | CLONE_ACL)) != 0 {
            code = errno
        }
        var preserved = true
        if code != 0 {
            switch code {
            case EXDEV, ENOTSUP:
                throw SnapshotStore.Problem.cloneUnsupported(path: path, errno: code)
            case ENOSPC, EDQUOT:
                // The volume is full: copyfile would fail the same way. The capture is retried.
                throw StoreFiles.Problem.system("clonefile", path: path, errno: code)
            case ENOENT:
                seen.remove(key)
                return
            case EACCES, EPERM:
                // Not readable: copyfile could not read it either (and reports ENOTSUP for it).
                outcome.unreadable.append(path)
                if !unchanged(key, info, kind, issue: .unreadable) {
                    outcome.entries.append(draft(path, kind, info, storedPath: nil, issue: .unreadable))
                }
                return
            default:
                // An item that became dataless since it was looked at is skipped, never downloaded.
                var now = stat()
                if fstatat(directoryFD, name, &now, AT_SYMLINK_NOFOLLOW) == 0, isDataless(now, path) {
                    outcome.dataless.append(path)
                    outcome.entries.append(draft(path, kind, now, storedPath: nil, issue: .dataless))
                    return
                }
                switch try copyWithCopyfile(name, from: directoryFD, to: destinationFD, path: path, info: info) {
                case .copied(let allPreserved): preserved = allPreserved
                case .unsupported(let error): throw SnapshotStore.Problem.cloneUnsupported(path: path, errno: error)
                case .gone:
                    seen.remove(key)
                    return
                case .unreadable:
                    outcome.unreadable.append(path)
                    if !unchanged(key, info, kind, issue: .unreadable) {
                        outcome.entries.append(draft(path, kind, info, storedPath: nil, issue: .unreadable))
                    }
                    return
                }
            }
        }
        var linkTarget: Data?
        if kind == .symlink {
            var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
            let length = readlinkat(destinationFD, name, &buffer, buffer.count)
            guard length >= 0 else { throw StoreFiles.Problem.system("readlinkat", path: path, errno: errno) }
            linkTarget = Data(buffer[0..<length])
        }
        if !preserved { outcome.metadataNotPreserved.append(path) }
        outcome.entries.append(draft(path, kind, info, storedPath: storedPath(path),
                                     issue: preserved ? nil : .metadataNotPreserved, linkTarget: linkTarget))
        outcome.copied += 1
        job.progress?.copied(bytes: Int64(info.st_size))
        job.hooks.afterCopy?(outcome.copied)
        DurableSteps.passed("copy")
    }

    private enum FallbackResult {
        case copied(allPreserved: Bool)
        case unsupported(Int32)
        case gone
        case unreadable
    }

    /// The fallback after a clone error: `copyfile` with `COPYFILE_CLONE_FORCE`, which clones or fails
    /// (never `COPYFILE_CLONE`, which would quietly copy the data). It needs paths: they are taken
    /// from the open directories (`F_GETPATH`), and the item itself is never followed. The dates are
    /// checked afterwards and set if they differ.
    private func copyWithCopyfile(_ name: String, from directoryFD: Int32, to destinationFD: Int32, path: String,
                                  info: stat) throws -> FallbackResult {
        let source = try WatchCheck.currentPath(of: directoryFD, fallback: path) + "/" + name
        let target = try WatchCheck.currentPath(of: destinationFD, fallback: path) + "/" + name
        let flags = copyfile_flags_t(COPYFILE_CLONE_FORCE | COPYFILE_ALL | COPYFILE_NOFOLLOW)
        guard copyfile(source, target, nil, flags) == 0 else {
            let code = errno
            unlinkat(destinationFD, name, 0)  // nothing half-made stays in the snapshot
            switch code {
            case EXDEV, ENOTSUP: return .unsupported(code)
            case ENOENT: return .gone
            case EACCES, EPERM: return .unreadable
            default: throw StoreFiles.Problem.system("copyfile", path: path, errno: code)
            }
        }
        var copy = stat()
        guard fstatat(destinationFD, name, &copy, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw StoreFiles.Problem.system("fstatat", path: path, errno: errno)
        }
        var preserved = copy.st_mode == info.st_mode && copy.st_flags == info.st_flags
        if FileTime(copy.st_birthtimespec) != FileTime(info.st_birthtimespec)
            || FileTime(copy.st_mtimespec) != FileTime(info.st_mtimespec) {
            var request = StoreUnlock.attributes(common: ATTR_CMN_CRTIME | ATTR_CMN_MODTIME)
            var times = (info.st_birthtimespec, info.st_mtimespec)
            if setattrlistat(destinationFD, name, &request, &times, MemoryLayout.size(ofValue: times),
                             UInt32(FSOPT_NOFOLLOW)) != 0 {
                let code = errno
                if DiskFull.isFull(code) {  // not the item's fault: the capture is retried (see above)
                    unlinkat(destinationFD, name, 0)
                    throw StoreFiles.Problem.system("setattrlistat", path: path, errno: code)
                }
                preserved = false
            }
        }
        return .copied(allPreserved: preserved)
    }

    /// Gives a filled directory copy its original's extended attributes, ACL, mode, dates and flags,
    /// in that order (a `uchg` flag would block the rest). Returns false if any could not be set.
    /// A full volume throws instead: it says nothing about the item, and a copy recorded without its
    /// metadata would stay so until the folder next changes (only changed items are looked at
    /// again); the capture fails and is retried once there is space.
    private func applyDirectoryMetadata(from sourceFD: Int32, _ info: stat, to copyFD: Int32,
                                        path: String) throws -> Bool {
        var preserved = true
        func check(_ call: String, _ succeeded: Bool) throws {
            guard !succeeded else { return }
            let code = errno
            if DiskFull.isFull(code) { throw StoreFiles.Problem.system(call, path: path, errno: code) }
            preserved = false
        }
        try check("fcopyfile", fcopyfile(sourceFD, copyFD, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL)) == 0)
        try check("fchmod", fchmod(copyFD, info.st_mode & 0o7777) == 0)
        var request = StoreUnlock.attributes(common: ATTR_CMN_CRTIME | ATTR_CMN_MODTIME)
        var times = (info.st_birthtimespec, info.st_mtimespec)
        try check("fsetattrlist", fsetattrlist(copyFD, &request, &times, MemoryLayout.size(ofValue: times), 0) == 0)
        let ownerFlags = info.st_flags & UInt32(UF_SETTABLE)
        if ownerFlags != 0 { try check("fchflags", fchflags(copyFD, ownerFlags) == 0) }
        if info.st_flags & UInt32(SF_SETTABLE) != 0 { preserved = false }  // only root can set these
        return preserved
    }

    // MARK: Helpers

    private func isDataless(_ info: stat, _ path: String) -> Bool {
        info.st_flags & UInt32(SF_DATALESS) != 0 || job.hooks.isDataless?(path) == true
    }

    /// Whether the history's newest entry for `key` already describes the item.
    private func unchanged(_ key: String, _ info: stat, _ kind: EntryKind, issue: EntryIssue?) -> Bool {
        guard let entry = job.current[key], entry.kind == kind, entry.issue == issue else { return false }
        return entry.inode == UInt64(info.st_ino) && entry.mode == UInt16(info.st_mode)
            && entry.bsdFlags == info.st_flags && entry.mtime == FileTime(info.st_mtimespec)
            && entry.ctime == FileTime(info.st_ctimespec) && (kind == .dir || entry.size == Int64(info.st_size))
    }

    private func storedPath(_ path: String) -> String {
        job.storedPrefix + "/" + path
    }

    private func draft(_ path: String, _ kind: EntryKind, _ info: stat, storedPath: String?, issue: EntryIssue?,
                       linkTarget: Data? = nil) -> EntryDraft {
        EntryDraft(relativePath: path, kind: kind, inode: UInt64(info.st_ino), size: Int64(info.st_size),
                   mode: UInt16(info.st_mode), bsdFlags: info.st_flags, mtime: FileTime(info.st_mtimespec),
                   btime: FileTime(info.st_birthtimespec), ctime: FileTime(info.st_ctimespec),
                   linkTarget: linkTarget, storedPath: storedPath, issue: issue)
    }

    private func directoryNames(_ fd: Int32, path: String) throws -> [String] {
        let copy = dup(fd)
        guard copy >= 0, let stream = fdopendir(copy) else {
            let code = errno
            if copy >= 0 { close(copy) }
            throw StoreFiles.Problem.system("fdopendir", path: path, errno: code)
        }
        defer { closedir(stream) }
        return StoreFiles.readNames(stream)
    }
}

/// A directory in the snapshot being written, created only when something goes into it.
private final class Destination {
    private let parent: Destination?
    private let name: String
    private var fd: Int32

    init(rootFD: Int32) {
        parent = nil
        name = ""
        fd = rootFD
    }

    init(parent: Destination, name: String) {
        self.parent = parent
        self.name = name
        fd = -1
    }

    deinit { if fd >= 0 { close(fd) } }

    func open() throws -> Int32 {
        if fd >= 0 { return fd }
        guard let parent else { throw StoreFiles.Problem.notADirectory(name) }
        let parentFD = try parent.open()
        if mkdirat(parentFD, name, 0o700) != 0 && errno != EEXIST {
            throw StoreFiles.Problem.system("mkdirat", path: name, errno: errno)
        }
        fd = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw StoreFiles.Problem.system("openat", path: name, errno: errno) }
        return fd
    }
}
