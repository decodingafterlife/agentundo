import CryptoKit
import Darwin
import Foundation
import Testing
@testable import UndoKit
import UndoTestSupport

/// A watched folder on the current test volume, with the engine started on the same volume as the
/// agent starts it, and a snapshot store.
struct StoreFixture {
    let volume: TemporaryAPFSVolume
    let locations: EngineLocations
    let watched: String
    let clock: TestWallClock
    let journal: Journal
    let store: SnapshotStore
    var layout: StoreLayout { StoreLayout(root: locations.storeRoot) }

    init(hooks: StoreTestHooks = StoreTestHooks(), files: [String: String] = [:]) async throws {
        volume = try TemporaryAPFSVolume.requireCurrent()
        locations = try volume.makeEngineLocations()
        watched = try volume.makeScratchDirectory(named: "watched").path
        clock = TestWallClock()
        journal = try await HistoryStartup.open(locations: locations, clock: clock).journal
        store = try await SnapshotStore.open(journal: journal, locations: locations, hooks: hooks)
        for (path, contents) in files { try write(path, contents) }
    }

    /// Runs `body` with a new fixture and closes the history afterwards, even if `body` fails.
    static func with<T>(hooks: StoreTestHooks = StoreTestHooks(), files: [String: String] = [:],
                        _ body: (StoreFixture) async throws -> T) async throws -> T {
        let fixture = try await StoreFixture(hooks: hooks, files: files)
        do {
            let result = try await body(fixture)
            try await fixture.journal.close()
            return result
        } catch {
            try? await fixture.journal.close()
            throw error
        }
    }

    func path(_ relative: String) -> String { watched + "/" + relative }

    /// Writes a file with Darwin calls, creating folders as needed, so names keep their exact bytes
    /// (`URL` and `FileManager` would store them decomposed).
    func write(_ relative: String, _ contents: String) throws {
        var directory = watched
        for component in relative.split(separator: "/").dropLast() {
            directory += "/" + component
            guard mkdir(directory, 0o755) == 0 || errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        let fd = open(path(relative), O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let bytes = Array(contents.utf8)
        guard bytes.isEmpty || Darwin.write(fd, bytes, bytes.count) == bytes.count else { throw POSIXError(.EIO) }
    }

    func storedPath(_ entry: Entry) -> String? { entry.storedPath.map(layout.path(of:)) }

    /// Absolute path of an entry's copy; throws if it has none.
    func copyPath(_ entry: Entry) throws -> String {
        guard let stored = storedPath(entry) else { throw MissingCopy(path: entry.relativePath) }
        return stored
    }

    /// The entry for `path` in the snapshot a capture recorded; throws if there is none.
    func entry(_ folder: FolderID, _ result: CaptureResult, _ path: String) async throws -> Entry {
        guard let snapshot = result.snapshot else { throw MissingCopy(path: "(no snapshot)") }
        guard let entry = try await tree(folder, at: snapshot)[path] else { throw MissingCopy(path: path) }
        return entry
    }

    /// Absolute path of the copy of `path` among `entries`; throws if there is none.
    func copy(_ entries: [String: Entry], _ path: String) throws -> String {
        guard let entry = entries[path], let stored = storedPath(entry) else { throw MissingCopy(path: path) }
        return stored
    }

    /// Entries recorded in one snapshot, by relative path.
    func entries(in snapshot: Snapshot) async throws -> [String: Entry] {
        let rows = try await journal.withReader {
            try Entry.fetchAll($0, sql: "SELECT * FROM entries WHERE snapshot_id = ?", arguments: [snapshot.id])
        }
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.relativePath, $0) })
    }

    /// Entries a capture recorded, by relative path; throws if it recorded nothing.
    func recorded(_ result: CaptureResult) async throws -> [String: Entry] {
        guard let snapshot = result.snapshot else { throw MissingCopy(path: "(no snapshot)") }
        return try await entries(in: snapshot)
    }

    /// Everything that existed at a snapshot, by relative path.
    func tree(_ folder: FolderID, at snapshot: Snapshot) async throws -> [String: Entry] {
        Dictionary(uniqueKeysWithValues: try await journal.tree(folder: folder, at: snapshot.id).map { ($0.relativePath, $0) })
    }

    /// Store-relative names of everything below the store root that ends in `.partial`, at any depth
    /// of the top two levels.
    func partialDirectories() throws -> [String] {
        var found: [String] = []
        for top in try StoreFiles.namesBlocking(in: layout.root) ?? [] {
            if top.hasSuffix(".partial") { found.append(top) }
            guard try StoreFiles.isDirectoryBlocking(layout.path(of: top)) else { continue }
            for child in try StoreFiles.namesBlocking(in: layout.path(of: top)) ?? [] where child.hasSuffix(".partial") {
                found.append(top + "/" + child)
            }
        }
        return found
    }
}

private let slowFileWork = DispatchQueue(label: "StoreTests.slowFileWork", attributes: .concurrent)

/// Runs slow file work (writing thousands of files, writing or hashing 100 MB) on its own queue, never
/// on Swift concurrency's cooperative pool: the pool has one thread per core (3 on CI runners), and
/// a test blocking it delays unrelated tests, such as the XPC deadline tests.
func offPool<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        slowFileWork.async { continuation.resume(with: Result { try work() }) }
    }
}

struct MissingCopy: Error, CustomStringConvertible {
    var path: String
    var description: String { "no copy recorded for \(path)" }
}

func hashOf(_ path: String) throws -> String {
    SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: path))).map { String(format: "%02x", $0) }.joined()
}

func lstatOf(_ path: String) throws -> stat {
    var info = stat()
    guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return info
}

/// Extended attributes of an item (not following a symlink), by name.
func extendedAttributes(_ path: String) throws -> [String: Data] {
    let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
    guard size >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    guard size > 0 else { return [:] }
    var names = [CChar](repeating: 0, count: size)
    guard listxattr(path, &names, size, XATTR_NOFOLLOW) == size else { throw POSIXError(.EIO) }
    var result: [String: Data] = [:]
    for name in names.split(separator: 0).map({ String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }) {
        let length = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
        guard length >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var value = [UInt8](repeating: 0, count: length)
        guard getxattr(path, name, &value, length, 0, XATTR_NOFOLLOW) == length else { throw POSIXError(.EIO) }
        result[name] = Data(value)
    }
    return result
}

func setExtendedAttribute(_ path: String, _ name: String, _ value: Data) throws {
    let result = value.withUnsafeBytes { setxattr(path, name, $0.baseAddress, value.count, 0, XATTR_NOFOLLOW) }
    guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

/// The item's ACL as text (not following a symlink); nil if it has none.
func aclText(_ path: String) -> String? {
    guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return nil }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    guard let text = acl_to_text(acl, nil) else { return nil }
    defer { acl_free(UnsafeMutableRawPointer(text)) }
    // The text names the group by UUID and name; both are stable for "everyone".
    return String(cString: text)
}

/// Adds an "everyone deny delete" entry to the item's ACL (not following a symlink).
func denyDelete(_ path: String) throws {
    // ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C is the "everyone" group.
    let text = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:delete\n"
    guard let acl = acl_from_text(text) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL) }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    guard acl_set_link_np(path, ACL_TYPE_EXTENDED, acl) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

/// Sets modification and creation dates to the nanosecond (not following a symlink).
func setDates(_ path: String, modified: timespec, created: timespec) throws {
    var request = attrlist()
    request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    request.commonattr = attrgroup_t(bitPattern: ATTR_CMN_CRTIME | ATTR_CMN_MODTIME)
    var times = (created, modified)
    guard setattrlist(path, &request, &times, MemoryLayout.size(ofValue: times), UInt32(FSOPT_NOFOLLOW)) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

/// Bytes of a file not shared with any other file (APFS `ATTR_CMNEXT_PRIVATESIZE`): about zero for
/// a fresh clone.
/// The physical position on the device of byte `offset` of a file (`F_LOG2PHYS_EXT`). A clone and
/// its original share their blocks, so the same offset maps to the same position in both until one
/// of them is written; a separate copy of the data has its own blocks.
func physicalOffset(_ path: String, at offset: off_t) throws -> off_t {
    let fd = open(path, O_RDONLY | O_NOFOLLOW)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    // Data not yet written out has no blocks to map (EINVAL); writing it out first changes nothing
    // about which blocks it shares.
    guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    var mapping = log2phys(l2p_flags: 0, l2p_contigbytes: 1, l2p_devoffset: offset)
    guard fcntl(fd, F_LOG2PHYS_EXT, &mapping) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return mapping.l2p_devoffset
}

/// Offsets (first, middle and last megabyte) where `copy` does not use the same blocks as
/// `original`, as "offset: original -> copy". Empty means the copy is a clone sharing them.
func unsharedBlocks(_ copy: String, of original: String) throws -> [String] {
    let size = try lstatOf(original).st_size
    let megabyte: off_t = 1024 * 1024
    return try [0, size / 2, max(0, size - megabyte)].compactMap { offset in
        let (a, b) = (try physicalOffset(original, at: offset), try physicalOffset(copy, at: offset))
        return a == b ? nil : "\(offset): \(a) -> \(b)"
    }
}

/// Bytes of `path` not shared with any other file (`ATTR_CMNEXT_PRIVATESIZE`): about zero for a clone.
func privateSize(_ path: String) throws -> Int64 {
    var request = attrlist()
    request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
    request.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
    // The reply is packed: a UInt32 length, then the Int64 size at offset 4. It must be read from
    // raw bytes: a (UInt32, Int64) tuple puts that offset in padding, which Swift does not keep when
    // it writes the buffer back, so the size read from it was garbage.
    var buffer = [UInt8](repeating: 0, count: 12)
    guard getattrlist(path, &request, &buffer, buffer.count,
                      UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW)) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return buffer.withUnsafeBytes { bytes in
        precondition(bytes.loadUnaligned(as: UInt32.self) >= 12, "short getattrlist reply")
        return bytes.loadUnaligned(fromByteOffset: 4, as: Int64.self)
    }
}

func freeBytes(_ path: String) throws -> Int64 {
    var info = statfs()
    guard statfs(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return Int64(info.f_bavail) * Int64(info.f_bsize)
}

/// Time limits are five times looser on CI runners, whose speed varies.
let timingSlack: Double = ProcessInfo.processInfo.environment["CI"] == "true" ? 5 : 1
