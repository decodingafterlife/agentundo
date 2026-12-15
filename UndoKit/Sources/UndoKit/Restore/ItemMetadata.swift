import CryptoKit
import Darwin
import Foundation

/// Extended attributes that macOS writes by itself, without anyone changing the item. A restore
/// never compares them (so a preview does not list items nobody changed) and never sets or removes
/// them on a folder. A file that is restored for another change comes back as its copy is, with the
/// ones it had then.
///
/// Measured on macOS 26.6 (open in TextEdit and in Preview, Quick Look thumbnail and panel, a folder
/// opened in Finder, Finder tags): opening added `com.apple.lastuseddate#PS` (TextEdit, Preview) and
/// `com.apple.quarantine` (Preview); Quick Look and the Finder window added nothing. Finder tags add
/// `com.apple.FinderInfo` and `com.apple.metadata:_kMDItemUserTags`: the user set those, so they are
/// NOT on this list and a restore brings them back.
public enum SystemExtendedAttributes {
    public static let names: Set<String> = [
        // When the item was last opened, written by Launch Services on every open.
        "com.apple.lastuseddate#PS",
        // Gatekeeper's quarantine: added by downloads and by sandboxed apps that open the item. A
        // restore must never remove (or add) a security marking.
        "com.apple.quarantine",
        // Access a sandboxed app was granted to the item, and which app wrote it: maintained and
        // protected by the system (a process cannot set or remove them).
        "com.apple.macl",
        "com.apple.provenance",
    ]

    public static func contains(_ name: String) -> Bool { names.contains(name) }
}

/// An item's extended attributes (system-maintained ones left out) and ACL entries: what a restore
/// compares between an item and its store copy, beyond what the history records.
struct ItemMetadata: Equatable, Sendable {
    var xattrs: [String: [UInt8]]
    /// The ACL's entry count, flags and entries (`kauth_acl`), nil if it has none. The owner and
    /// group GUIDs of the `kauth_filesec` around it are not part of the ACL.
    var aclEntries: [UInt8]?

    var digest: String {
        var data = Data()
        for name in xattrs.keys.sorted(by: { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }) {
            data += Data(name.utf8) + Data([0]) + Data(String(xattrs[name]!.count).utf8) + Data([0]) + Data(xattrs[name]!)
        }
        data += Data("acl".utf8) + Data(aclEntries ?? [])
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// What differs from `other`, in words for a preview.
    func differences(from other: ItemMetadata) -> [String] {
        var details: [String] = []
        if xattrs != other.xattrs { details.append("extended attributes") }
        if aclEntries != other.aclEntries { details.append("ACL") }
        return details
    }

    /// Reads the open item `fd` (a file or folder).
    static func read(_ fd: Int32) throws -> ItemMetadata {
        ItemMetadata(xattrs: try readExtendedAttributes(fd), aclEntries: try RestoreACL.entries(of: try RestoreACL.read(fd)))
    }

    static func readExtendedAttributes(_ fd: Int32) throws -> [String: [UInt8]] {
        var result: [String: [UInt8]] = [:]
        for name in try names(fd) where !SystemExtendedAttributes.contains(name) {
            let size = fgetxattr(fd, name, nil, 0, 0, 0)
            guard size >= 0 else { throw RestoreExecutor.Failure.system("fgetxattr", errno) }
            var value = [UInt8](repeating: 0, count: size)
            let read = value.withUnsafeMutableBytes { fgetxattr(fd, name, $0.baseAddress, size, 0, 0) }
            guard read >= 0 else { throw RestoreExecutor.Failure.system("fgetxattr", errno) }
            result[name] = Array(value.prefix(read))
        }
        return result
    }

    static func names(_ fd: Int32) throws -> [String] {
        let size = flistxattr(fd, nil, 0, 0)
        guard size >= 0 else { throw RestoreExecutor.Failure.system("flistxattr", errno) }
        guard size > 0 else { return [] }
        var buffer = [CChar](repeating: 0, count: size)
        let read = flistxattr(fd, &buffer, size, 0)
        guard read >= 0 else { throw RestoreExecutor.Failure.system("flistxattr", errno) }
        return buffer.prefix(read).split(separator: 0).map { String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
    }

    /// Makes the extended attributes of `fd` those of `source`: sets what differs, removes what
    /// `source` does not have. System-maintained attributes are left as they are on `fd`.
    static func copyExtendedAttributes(from source: Int32, to fd: Int32) throws {
        let wanted = try readExtendedAttributes(source)
        let present = try readExtendedAttributes(fd)
        for (name, _) in present where wanted[name] == nil {
            guard fremovexattr(fd, name, 0) == 0 else { throw RestoreExecutor.Failure.system("fremovexattr", errno) }
        }
        for (name, value) in wanted where present[name] != value {
            let result = value.withUnsafeBytes { fsetxattr(fd, name, $0.baseAddress, $0.count, 0, 0) }
            guard result == 0 else { throw RestoreExecutor.Failure.system("fsetxattr", errno) }
        }
    }
}

/// How an item compares with its store copy beyond what the history records: the differences in
/// words (empty: none) and a digest of the item's metadata now, for the plan hash.
struct MetadataCheck: Sendable, Equatable {
    var details: [String]
    var digest: String
}

/// The comparisons a restore plan needs, read before planning (`RestorePlanner` is pure):
/// - every folder that is a folder then and now: its extended attributes and ACL (the history does
///   not record them, and a folder's change time moves with its contents);
/// - every file whose only difference from the target version is its change time (same inode,
///   size, dates, mode and flags): its data too, so a file that was only opened (macOS then writes
///   system attributes) is not listed as changed.
enum MetadataChecks {
    struct Candidate: Sendable {
        var key: String
        /// Exact relative path on disk now.
        var currentPath: String
        var inode: UInt64
        /// Relative to the store root.
        var stored: String
        var isFile: Bool
        var size: Int64
    }

    /// Files larger than this are not compared byte by byte: they count as changed.
    static let dataLimit: Int64 = 64 << 20

    static func candidates(target: [String: Entry], latest: [String: Entry], disk: RestoreDisk) -> [Candidate] {
        var result: [Candidate] = []
        for (key, then) in target where !key.isEmpty {
            guard let now = disk.items[key], let stored = then.storedPath, !now.dataless, !now.unsupported,
                  now.kind == then.kind else { continue }
            if then.kind == .dir {
                result.append(Candidate(key: key, currentPath: now.path, inode: now.inode, stored: stored, isFile: false, size: 0))
            } else if then.kind == .file {
                if let entry = latest[key], entry.id == then.id, now.matches(entry) { continue }  // unchanged by the history
                guard now.inode == then.inode, now.size == then.size, now.mtime == then.mtime, now.btime == then.btime,
                      now.mode == then.mode, now.flags == then.bsdFlags else { continue }
                result.append(Candidate(key: key, currentPath: now.path, inode: now.inode, stored: stored, isFile: true, size: now.size))
            }
        }
        return result
    }

    static func readBlocking(_ candidates: [Candidate], folderPath: String, device: dev_t, rootInode: UInt64?,
                             storeRoot: String) throws -> [String: MetadataCheck] {
        guard !candidates.isEmpty else { return [:] }
        return try StoreFiles.withoutMaterializing {
            let (rootFD, _) = try RestoreDisk.openRoot(folderPath, device: device, rootInode: rootInode)
            defer { close(rootFD) }
            let storeFD = open(storeRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard storeFD >= 0 else { throw StoreFiles.Problem.system("open", path: storeRoot, errno: errno) }
            defer { close(storeFD) }
            var current = Descriptors(root: rootFD, label: folderPath)
            var store = Descriptors(root: storeFD, label: storeRoot)
            defer {
                current.closeAll()
                store.closeAll()
            }
            var result: [String: MetadataCheck] = [:]
            for candidate in candidates {
                result[candidate.key] = try check(candidate, current: &current, store: &store)
            }
            return result
        }
    }

    private static let unreadable = MetadataCheck(details: ["extended attributes or ACL (could not be read)"], digest: "unreadable")

    /// An item gone (or replaced by a symlink) since the walk.
    private struct Gone: Error {}

    private static func check(_ candidate: Candidate, current: inout Descriptors, store: inout Descriptors) throws -> MetadataCheck {
        do {
            return try compare(candidate, current: &current, store: &store)
        } catch is Gone {
            return MetadataCheck(details: ["contents or metadata"], digest: "gone")
        }
    }

    private static func compare(_ candidate: Candidate, current: inout Descriptors, store: inout Descriptors) throws -> MetadataCheck {
        guard let now = try current.openItem(candidate.currentPath, folder: !candidate.isFile) else { return unreadable }
        defer { close(now) }
        var info = stat()
        guard fstat(now, &info) == 0 else { throw RestoreExecutor.Failure.system("fstat", errno) }
        if UInt64(info.st_ino) != candidate.inode {
            return MetadataCheck(details: ["contents or metadata"], digest: "replaced")  // changed since the walk
        }
        let nowMetadata = try ItemMetadata.read(now)
        guard let copy = try store.openItem(candidate.stored, folder: !candidate.isFile) else {
            return MetadataCheck(details: unreadable.details, digest: nowMetadata.digest)
        }
        defer { close(copy) }
        var details = nowMetadata.differences(from: try ItemMetadata.read(copy))
        if candidate.isFile, !(try sameData(now, copy, size: candidate.size)) { details.insert("contents", at: 0) }
        return MetadataCheck(details: details, digest: nowMetadata.digest)
    }

    private static func sameData(_ a: Int32, _ b: Int32, size: Int64) throws -> Bool {
        guard size <= dataLimit else { return false }
        let chunk = 1 << 20
        var left = [UInt8](repeating: 0, count: chunk), right = [UInt8](repeating: 0, count: chunk)
        var offset: off_t = 0
        while true {
            let readLeft = left.withUnsafeMutableBytes { pread(a, $0.baseAddress, chunk, offset) }
            let readRight = right.withUnsafeMutableBytes { pread(b, $0.baseAddress, chunk, offset) }
            guard readLeft >= 0, readRight >= 0 else { throw RestoreExecutor.Failure.system("pread", errno) }
            if readLeft != readRight || left.prefix(readLeft) != right.prefix(readRight) { return false }
            if readLeft == 0 { return true }
            offset += off_t(readLeft)
        }
    }

    /// Folders opened from a root, one component at a time, never following a symlink.
    private struct Descriptors {
        let root: Int32
        let label: String
        var folders: [String: Int32] = [:]

        init(root: Int32, label: String) {
            self.root = root
            self.label = label
        }

        mutating func closeAll() {
            for fd in folders.values { close(fd) }
            folders = [:]
        }

        /// The folder at `path` ("" for the root), or nil if it cannot be opened for lack of permission.
        mutating func folder(_ path: String) throws -> Int32? {
            if path.isEmpty { return root }
            if let fd = folders[path] { return fd }
            let (parentPath, name) = split(path)
            guard let parent = try folder(parentPath) else { return nil }
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                if errno == EACCES || errno == EPERM { return nil }
                if errno == ENOENT || errno == ENOTDIR || errno == ELOOP { throw Gone() }
                throw StoreFiles.Problem.system("openat", path: label + "/" + path, errno: errno)
            }
            folders[path] = fd
            return fd
        }

        /// The item at `path`, opened read-only without following it (the caller closes it), or nil
        /// if it cannot be opened for lack of permission.
        mutating func openItem(_ path: String, folder isFolder: Bool) throws -> Int32? {
            let (parentPath, name) = split(path)
            guard let parent = try folder(parentPath) else { return nil }
            let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (isFolder ? O_DIRECTORY : 0))
            guard fd >= 0 else {
                if errno == EACCES || errno == EPERM { return nil }
                if errno == ENOENT || errno == ENOTDIR || errno == ELOOP { throw Gone() }
                throw StoreFiles.Problem.system("openat", path: label + "/" + path, errno: errno)
            }
            return fd
        }

        private func split(_ path: String) -> (String, String) {
            guard let slash = path.lastIndex(of: "/") else { return ("", path) }
            return (String(path[..<slash]), String(path[path.index(after: slash)...]))
        }
    }
}
