import CryptoKit
import Darwin
import Foundation

/// What is on disk now under a restore's scope: read with directory descriptors, never following
/// symlinks, never opening ignored items. Writes nothing.
struct RestoreDisk: Sendable {
    /// By path key.
    var items: [String: RestoreCurrentItem] = [:]
    /// The folders above each scope path, by key: nil where nothing is there now.
    var ancestors: [String: RestoreCurrentItem?] = [:]
    /// The watched folder itself.
    var root: RestoreCurrentItem
    var ignored = 0

    struct Job: Sendable {
        var folderPath: String
        var device: dev_t
        var rootInode: UInt64?
        /// Nil: the whole folder.
        var roots: [String]?
        var rules: IgnoreRules
        var excluded: Set<FileIdentity>
        var isDataless: (@Sendable (String) -> Bool)?
    }

    /// Opens the watched folder, checking it is still the one recorded (device and inode).
    static func openRoot(_ path: String, device: dev_t, rootInode: UInt64?) throws -> (Int32, stat) {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT || errno == ENOTDIR || errno == ELOOP { throw SnapshotStore.Problem.folderMissing(path) }
            throw StoreFiles.Problem.system("open", path: path, errno: errno)
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let code = errno
            close(fd)
            throw StoreFiles.Problem.system("fstat", path: path, errno: code)
        }
        guard info.st_dev == device else {
            close(fd)
            throw SnapshotStore.Problem.folderNotOnStoreVolume(path)
        }
        if let rootInode, UInt64(info.st_ino) != rootInode {
            close(fd)
            throw RestoreProblem.folderReplaced(path)
        }
        return (fd, info)
    }

    static func readBlocking(_ job: Job) throws -> RestoreDisk {
        try StoreFiles.withoutMaterializing {
            let (rootFD, rootInfo) = try openRoot(job.folderPath, device: job.device, rootInode: job.rootInode)
            defer { close(rootFD) }
            var disk = RestoreDisk(root: RestoreCurrentItem(path: "", rootInfo, kind: .dir))
            var walker = Walker(job: job, disk: disk)
            if let roots = job.roots {
                for root in roots { try walker.visitScopeRoot(root, rootFD: rootFD) }
            } else {
                walker.disk.root.keepsItems = try walker.walk(rootFD, path: "", keys: [])
            }
            disk = walker.disk
            return disk
        }
    }

    private struct Walker {
        let job: Job
        var disk: RestoreDisk

        /// Resolves the folders above `root` (exact names from the disk), then visits `root`.
        mutating func visitScopeRoot(_ root: String, rootFD: Int32) throws {
            let components = try PathKey.components(of: root).map(String.init)
            var fd = dup(rootFD)
            guard fd >= 0 else { throw StoreFiles.Problem.system("dup", path: job.folderPath, errno: errno) }
            defer { close(fd) }
            var exact: [String] = []
            var keys: [String] = []
            for (index, component) in components.enumerated() {
                let path = (exact + [component]).joined(separator: "/")
                let name = try Copier.nameOnDisk(component, in: fd, path: path) ?? component
                exact.append(name)
                keys.append(PathKey.componentKey(Substring(name), caseSensitive: job.rules.caseSensitive))
                let relative = exact.joined(separator: "/")
                let key = keys.joined(separator: "/")
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    guard errno == ENOENT else { throw StoreFiles.Problem.system("fstatat", path: relative, errno: errno) }
                    // Missing: this folder and every folder below it on the way to the path.
                    var missingKeys = keys
                    for later in index..<(components.count - 1) {
                        if later > index {
                            missingKeys.append(PathKey.componentKey(Substring(components[later]),
                                                                    caseSensitive: job.rules.caseSensitive))
                        }
                        disk.ancestors[missingKeys.joined(separator: "/")] = .some(nil)
                    }
                    return
                }
                if index == components.count - 1 {
                    if job.rules.matches(keys: keys[...], isDirectory: info.st_mode & S_IFMT == S_IFDIR) {
                        disk.ignored += 1
                        return
                    }
                    try visit(name, in: fd, info: info, path: relative, keys: keys)
                    return
                }
                guard info.st_mode & S_IFMT == S_IFDIR else {
                    disk.ancestors[key] = item(relative, info)
                    return
                }
                disk.ancestors[key] = item(relative, info)
                let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw StoreFiles.Problem.system("openat", path: relative, errno: errno) }
                close(fd)
                fd = child
            }
        }

        /// Lists a folder's items into `disk`. Returns whether it holds something a restore keeps.
        mutating func walk(_ fd: Int32, path: String, keys: [String]) throws -> Bool {
            var keeps = false
            for name in try names(fd, path: path) {
                let childPath = path.isEmpty ? name : path + "/" + name
                let childKeys = keys + [PathKey.componentKey(Substring(name), caseSensitive: job.rules.caseSensitive)]
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno == ENOENT { continue }
                    throw StoreFiles.Problem.system("fstatat", path: childPath, errno: errno)
                }
                if job.rules.matches(keys: childKeys[...], isDirectory: info.st_mode & S_IFMT == S_IFDIR) {
                    disk.ignored += 1
                    keeps = true
                    continue
                }
                if job.excluded.contains(FileIdentity(info)) {
                    keeps = true
                    continue
                }
                if try visit(name, in: fd, info: info, path: childPath, keys: childKeys) { keeps = true }
            }
            return keeps
        }

        /// Records one item (and walks into it if it is a folder). Returns whether a folder holding
        /// it must be kept.
        @discardableResult
        mutating func visit(_ name: String, in fd: Int32, info: stat, path: String, keys: [String]) throws -> Bool {
            let key = keys.joined(separator: "/")
            var current = try withACL(item(path, info), name: name, in: fd)
            if current.unsupported || current.dataless {
                disk.items[key] = current
                return true
            }
            if current.kind == .dir {
                let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if child < 0 {
                    // Unreadable: what is inside is unknown, so the folder is never deleted.
                    current.keepsItems = true
                } else {
                    defer { close(child) }
                    current.keepsItems = try walk(child, path: path, keys: keys)
                }
            }
            disk.items[key] = current
            return current.keepsItems
        }

        func item(_ path: String, _ info: stat) -> RestoreCurrentItem {
            let kind: EntryKind
            var unsupported = false
            switch info.st_mode & S_IFMT {
            case S_IFREG: kind = .file
            case S_IFDIR: kind = .dir
            case S_IFLNK: kind = .symlink
            default:
                kind = .file
                unsupported = true
            }
            if info.st_dev != job.device { unsupported = true }
            let dataless = info.st_flags & UInt32(SF_DATALESS) != 0 || job.isDataless?(path) == true
            return RestoreCurrentItem(path: path, info, kind: kind, dataless: dataless, unsupported: unsupported)
        }

        /// Reads whether the item's ACL denies deleting it (APFS keeps no ACL on a symlink).
        func withACL(_ item: RestoreCurrentItem, name: String, in fd: Int32) throws -> RestoreCurrentItem {
            guard item.kind != .symlink, !item.unsupported, !item.dataless,
                  let acl = try RestoreACL.read(name, in: fd) else { return item }
            var item = item
            item.deniesDelete = RestoreACL.deniesDelete(acl)
            return item
        }

        func names(_ fd: Int32, path: String) throws -> [String] {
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
}

/// Turns the state at the target time and the state on disk into a restore plan. Pure: no I/O.
enum RestorePlanner {
    struct Input {
        var folder: Folder
        var scope: RestoreScope
        var point: RestorePoint
        var targetSnapshot: Snapshot
        var targetTime: Date
        /// Present entries at the target snapshot under the scope (and the folders above each scope
        /// path), by key.
        var target: [String: Entry]
        /// The newest entry of each path under the scope, by key.
        var latest: [String: Entry]
        var disk: RestoreDisk
        /// Extended attributes, ACL (and for files whose only change is their change time, data)
        /// compared with the store copies, by key (`MetadataChecks`).
        var metadata: [String: MetadataCheck] = [:]
        /// Scope paths by key (nil: the whole folder).
        var rootKeys: [String]?
        var gapNotice: GapNotice?
        var user: uid_t
    }

    static func plan(_ input: Input) -> RestorePlan {
        var actions: [String: RestoreAction] = [:]
        var cannot: [String: RestoreCannot] = [:]
        var unchanged = 0
        let disk = input.disk

        func inScope(_ key: String) -> Bool {
            guard let roots = input.rootKeys else { return true }
            return roots.contains { key == $0 || key.hasPrefix($0 + "/") }
        }
        func parentKey(_ key: String) -> String {
            guard let slash = key.lastIndex(of: "/") else { return "" }
            return String(key[..<slash])
        }
        /// The folder a path is in, as it is now (nil if no folder is there now).
        func parentNow(_ key: String) -> RestoreCurrentItem? {
            let parent = parentKey(key)
            if parent.isEmpty { return disk.root }
            var found: RestoreCurrentItem?
            if let item = disk.items[parent] {
                found = item
            } else if let ancestor = disk.ancestors[parent] {
                found = ancestor
            }
            return found?.kind == .dir ? found : nil
        }
        /// Why the item (and the folder it is in) cannot be changed, or whether it needs unlocking.
        func lockState(_ item: RestoreCurrentItem?, parentOf key: String) -> (locked: Bool, cannot: RestoreCannot.Reason?) {
            let userLocks = UInt32(UF_IMMUTABLE | UF_APPEND), systemLocks = UInt32(SF_IMMUTABLE | SF_APPEND)
            var locked = item?.deniesDelete == true
            for candidate in [item, parentNow(key)].compactMap({ $0 }) {
                if candidate.flags & systemLocks != 0 { return (false, .systemLocked) }
                if candidate.owner != input.user { return (false, .otherOwner) }
                if candidate.flags & userLocks != 0 { locked = true }
            }
            if let parent = parentNow(key), parent.mode & UInt16(S_IWUSR) == 0 { return (false, .readOnlyFolder) }
            return (locked, nil)
        }
        func copyProblem(_ entry: Entry) -> RestoreCannot.Reason? {
            switch entry.issue {
            case .missingCopy: return .missingCopy
            case .dataless: return .datalessThen
            case .unreadable: return .unreadableThen
            case .metadataNotPreserved, nil: break
            }
            if entry.kind != .dir && entry.storedPath == nil { return .noCopy }
            return nil
        }
        func lastComponent(_ path: String) -> Substring {
            path.split(separator: "/").last ?? Substring(path)
        }

        // Folders above the scope paths that are missing now are created; one that is a file or a
        // symlink now blocks everything below it.
        var blockedRoots: [String] = []
        for (key, now) in disk.ancestors {
            if let now {
                if now.kind != .dir { blockedRoots.append(key) }
            } else if let then = input.target[key], then.kind == .dir {
                actions[key] = RestoreAction(kind: .create, path: then.relativePath, details: ["folder above the restored path"],
                                             locked: false, removedWithParent: false, target: then, current: nil)
            }
        }

        let keys = Set(input.target.keys.filter(inScope)).union(disk.items.keys)
        for key in keys {
            if blockedRoots.contains(where: { key == $0 || key.hasPrefix($0 + "/") }) {
                let path = input.target[key]?.relativePath ?? disk.items[key]?.path ?? key
                cannot[key] = RestoreCannot(path: path, reason: .notAFolderInPath)
                continue
            }
            let then = input.target[key].flatMap { $0.kind == .deleted ? nil : $0 }
            let now = disk.items[key]
            switch (then, now) {
            case (nil, nil):
                continue
            case (let then?, nil):
                if let problem = copyProblem(then) {
                    cannot[key] = RestoreCannot(path: then.relativePath, reason: problem)
                    continue
                }
                let lock = lockState(nil, parentOf: key)
                if let reason = lock.cannot, parentNow(key) != nil {
                    cannot[key] = RestoreCannot(path: then.relativePath, reason: reason)
                    continue
                }
                actions[key] = RestoreAction(kind: .create, path: then.relativePath, details: [describe(then.kind) + " deleted since"],
                                             locked: lock.locked && parentNow(key) != nil, removedWithParent: false,
                                             target: then, current: nil)
            case (nil, let now?):
                if now.dataless || now.unsupported {
                    cannot[key] = RestoreCannot(path: now.path, reason: now.dataless ? .datalessNow : .unsupportedNow)
                    continue
                }
                let lock = lockState(now, parentOf: key)
                if let reason = lock.cannot {
                    cannot[key] = RestoreCannot(path: now.path, reason: reason)
                    continue
                }
                actions[key] = RestoreAction(kind: .delete, path: now.path, details: ["created after the target time"],
                                             locked: lock.locked, removedWithParent: false, target: nil, current: now)
            case (let then?, let now?):
                if now.dataless || now.unsupported {
                    cannot[key] = RestoreCannot(path: now.path, reason: now.dataless ? .datalessNow : .unsupportedNow)
                    continue
                }
                if let problem = copyProblem(then) {
                    cannot[key] = RestoreCannot(path: then.relativePath, reason: problem)
                    continue
                }
                var details: [String] = []
                let spelling = Array(lastComponent(then.relativePath).utf8) != Array(lastComponent(now.path).utf8)
                if then.kind != now.kind {
                    details.append("kind: \(describe(now.kind)) \u{2192} \(describe(then.kind))")
                } else if then.kind == .dir {
                    if UInt16(then.mode ?? 0) & 0o7777 != now.mode & 0o7777 { details.append("permissions") }
                    if then.bsdFlags != now.flags { details.append("flags") }
                    if then.btime != now.btime { details.append("creation date") }
                    details += input.metadata[key]?.details ?? []
                } else if let latest = input.latest[key], latest.id == then.id, now.matches(latest) {
                    // Unchanged since the target time (by the capture's test).
                } else if let check = input.metadata[key] {
                    // Only its change time moved: compared with its copy (data, xattrs, ACL).
                    details += check.details
                } else {
                    details.append("contents or metadata")
                }
                if spelling { details.append("name spelling") }
                if details.isEmpty {
                    unchanged += 1
                    continue
                }
                let lock = lockState(now, parentOf: key)
                if let reason = lock.cannot {
                    cannot[key] = RestoreCannot(path: then.relativePath, reason: reason)
                    continue
                }
                let kind: RestoreAction.Kind = then.kind == .dir && now.kind == .dir ? .metadata : .replace
                var current = now
                current.metadata = input.metadata[key]?.digest
                actions[key] = RestoreAction(kind: kind, path: then.relativePath, details: details, locked: lock.locked,
                                             removedWithParent: false, target: then, current: current)
            }
        }

        // Folders that are deleted, or replaced by a file or symlink, with their contents.
        let removedFolders = actions.filter { _, action in
            action.current?.kind == .dir && (action.kind == .delete || (action.kind == .replace && action.target?.kind != .dir))
        }.keys.sorted { $0.utf8.count > $1.utf8.count }
        for folder in removedFolders {
            guard var action = actions[folder] else { continue }
            let prefix = folder + "/"
            let blocking = cannot.contains { $0.key.hasPrefix(prefix) } || action.current?.keepsItems == true
            if action.kind == .replace {
                // The folder's contents go with it: one swap moves them out of the way.
                for (key, var child) in actions where key.hasPrefix(prefix) && child.kind == .delete {
                    child.removedWithParent = true
                    if child.locked { action.locked = true }
                    actions[key] = child
                }
                if blocking {
                    cannot[folder] = RestoreCannot(path: action.path, reason: .keepsItems)
                    actions[folder] = nil
                    for (key, child) in actions where key.hasPrefix(prefix) && child.removedWithParent {
                        actions[key] = nil
                        cannot[key] = RestoreCannot(path: child.path, reason: .parentNotRestorable)
                    }
                    continue
                }
                actions[folder] = action
            } else if blocking {
                // The folder stays; deleting what else is in it is still fine.
                cannot[folder] = RestoreCannot(path: action.path, reason: .keepsItems)
                actions[folder] = nil
            }
        }

        // Nothing is created inside a folder that cannot be restored.
        let blockedFolders = cannot.filter { key, _ in input.target[key]?.kind == .dir && disk.items[key]?.kind != .dir }.keys
        for folder in blockedFolders {
            for (key, action) in actions where key.hasPrefix(folder + "/") && action.kind != .delete {
                actions[key] = nil
                cannot[key] = RestoreCannot(path: action.path, reason: .parentNotRestorable)
            }
        }

        let orderedActions = actions.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }.map(\.value)
        let orderedCannot = cannot.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }.map(\.value)
        // Shown before the restore; the editor note comes with the result (`RestoreReport.notes`).
        var notes = [RestorePlan.undoNote]
        if let gap = input.gapNotice { notes.insert(gap.message, at: 0) }
        return RestorePlan(folderID: input.folder.id, folderPath: input.folder.path, scope: input.scope, point: input.point,
                           targetSnapshot: input.targetSnapshot, targetTime: input.targetTime, actions: orderedActions,
                           cannot: orderedCannot, unchanged: unchanged, ignored: disk.ignored, gapNotice: input.gapNotice,
                           notes: notes, hash: hash(input.targetSnapshot, orderedActions, orderedCannot))
    }

    static func describe(_ kind: EntryKind) -> String {
        switch kind {
        case .file: "file"
        case .dir: "folder"
        case .symlink: "symlink"
        case .deleted: "nothing"
        }
    }

    /// Over everything the plan would do and the state of each item it would change, so a plan made
    /// again just before running gets the same hash only if nothing relevant changed.
    static func hash(_ snapshot: Snapshot, _ actions: [RestoreAction], _ cannot: [RestoreCannot]) -> String {
        var text = "snapshot \(snapshot.id)\n"
        for action in actions {
            text += "\(action.kind.rawValue)\t\(action.path)\t\(action.locked)\t\(action.removedWithParent)\t\(action.target?.id ?? 0)"
            if let now = action.current {
                text += "\t\(now.path)\t\(now.kind.rawValue)\t\(now.inode)\t\(now.size)\t\(now.mode)\t\(now.flags)"
                text += "\t\(now.mtime.seconds).\(now.mtime.nanoseconds)\t\(now.ctime.seconds).\(now.ctime.nanoseconds)"
                text += "\t\(now.metadata ?? "-")"
            }
            text += "\n"
        }
        for item in cannot { text += "cannot\t\(item.path)\t\(item.reason.rawValue)\n" }
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
