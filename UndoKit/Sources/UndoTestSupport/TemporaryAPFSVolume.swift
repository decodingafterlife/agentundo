import Darwin
import Foundation
import UndoKit

/// A freshly created APFS volume on a sparse disk image, for integration tests: tests never touch
/// real user folders, and the image is detached and deleted afterwards.
///
/// Layout: `<temp>/agentundo-tests-<pid>-<uuid>/undotest.sparseimage`, mounted (hidden from Finder)
/// at `<same folder>/volume`. Watched folders and the engine's store live on the same volume, because
/// clones only work within one volume.
public final class TemporaryAPFSVolume: Sendable {
    public enum Problem: Error, CustomStringConvertible {
        case wrongFileSystem(String, expected: String)
        case noCurrentVolume

        public var description: String {
            switch self {
            case .wrongFileSystem(let type, let expected): "test volume is \(type), not \(expected)"
            case .noCurrentVolume: "no temporary APFS volume in scope; add .temporaryAPFSVolume to the suite"
            }
        }
    }

    /// The folder holding the image and the mount point.
    public let folder: URL
    public let imageURL: URL
    /// Mount point: the root of the volume.
    public let root: URL

    /// File systems a test volume can have. APFS unless a test needs a volume that cannot clone.
    public enum FileSystem: String, Sendable {
        case apfs = "APFS"
        case caseSensitiveAPFS = "Case-sensitive APFS"
        /// Mac OS Extended: no clones (`clonefile` fails with `ENOTSUP`).
        case hfsPlus = "HFS+"

        var typeName: String { self == .hfsPlus ? "hfs" : "apfs" }
    }

    /// The volume provided by the `.temporaryAPFSVolume` trait to the running suite or test.
    @TaskLocal public static var current: TemporaryAPFSVolume?

    public static func requireCurrent() throws -> TemporaryAPFSVolume {
        guard let current else { throw Problem.noCurrentVolume }
        return current
    }

    /// Cleans up images of dead test processes, once per process, before the first image is made.
    private static let processWideCleanup = Task {
        let report = await StaleImageCleanup.run()
        for kept in report.kept {
            FileHandle.standardError.write(Data("agentundo tests: left stale image: \(kept)\n".utf8))
        }
    }

    /// Creates and mounts a new volume in the system temporary directory, owned by this process.
    /// `caseSensitive` formats the volume as case-sensitive APFS instead of the macOS default.
    public static func create(sizeMegabytes: Int = 200, caseSensitive: Bool = false) async throws
        -> TemporaryAPFSVolume
    {
        try await create(sizeMegabytes: sizeMegabytes, fileSystem: caseSensitive ? .caseSensitiveAPFS : .apfs)
    }

    /// Creates a volume with the given file system. With `mountPoint` (an existing empty directory,
    /// for example inside another test volume), the volume is mounted there instead of next to its
    /// image.
    public static func create(sizeMegabytes: Int = 200, fileSystem: FileSystem, mountPoint: URL? = nil)
        async throws -> TemporaryAPFSVolume
    {
        await processWideCleanup.value
        return try await create(in: FileManager.default.temporaryDirectory, ownerPID: getpid(),
                                sizeMegabytes: sizeMegabytes, fileSystem: fileSystem, mountPoint: mountPoint)
    }

    /// Creates a volume under `parent`, recording `ownerPID` in the folder name. Exposed for the
    /// cleanup tests, which simulate a dead owner; other tests use `create(sizeMegabytes:)`.
    public static func create(in parent: URL, ownerPID: pid_t, sizeMegabytes: Int = 200,
                              caseSensitive: Bool = false) async throws -> TemporaryAPFSVolume
    {
        try await create(in: parent, ownerPID: ownerPID, sizeMegabytes: sizeMegabytes,
                         fileSystem: caseSensitive ? .caseSensitiveAPFS : .apfs, mountPoint: nil)
    }

    static func create(in parent: URL, ownerPID: pid_t, sizeMegabytes: Int, fileSystem: FileSystem,
                       mountPoint: URL?) async throws -> TemporaryAPFSVolume
    {
        let folder = URL(fileURLWithPath: canonicalPath(parent.path), isDirectory: true)
            .appendingPathComponent(StaleImageCleanup.folderName(ownerPID: ownerPID), isDirectory: true)
        let volume = TemporaryAPFSVolume(
            folder: folder,
            imageURL: folder.appendingPathComponent(StaleImageCleanup.imageFileName),
            root: mountPoint.map { URL(fileURLWithPath: canonicalPath($0.path), isDirectory: true) }
                ?? folder.appendingPathComponent(StaleImageCleanup.mountDirectoryName, isDirectory: true))
        try await Hdiutil.perform {
            try volume.createBlocking(sizeMegabytes: sizeMegabytes, fileSystem: fileSystem)
        }
        return volume
    }

    private func createBlocking(sizeMegabytes: Int, fileSystem: FileSystem) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        do {
            // hdiutil appends ".sparseimage" to the name for -type SPARSE.
            try Hdiutil.runBlocking(["create", "-size", "\(sizeMegabytes)m",
                                     "-fs", fileSystem.rawValue,
                                     "-volname", StaleImageCleanup.volumeName, "-type", "SPARSE", "-quiet",
                                     imageURL.deletingPathExtension().path])
            try Hdiutil.runBlocking(["attach", imageURL.path, "-nobrowse", "-noautoopen", "-owners", "on",
                                     "-mountpoint", root.path, "-quiet"])
            // Keep Spotlight off the volume. FSEvents logging stays on: watcher tests need history.
            fm.createFile(atPath: root.appendingPathComponent(".metadata_never_index").path, contents: nil)
            let type = fileSystemType
            guard type == fileSystem.typeName else { throw Problem.wrongFileSystem(type, expected: fileSystem.typeName) }
        } catch {
            try? destroyBlocking()
            throw error
        }
    }

    private init(folder: URL, imageURL: URL, root: URL) {
        self.folder = folder
        self.imageURL = imageURL
        self.root = root
    }

    /// A new, empty directory on the volume, unique to the caller.
    public func makeScratchDirectory(named name: String = "test") throws -> URL {
        let url = root.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    /// Engine locations (store, database, spool) on this volume, in a directory of their own.
    public func makeEngineLocations() throws -> EngineLocations {
        EngineLocations(root: try makeScratchDirectory(named: "AgentUndo"))
    }

    /// Whether the image is attached. Throws if hdiutil cannot tell, never guesses "no".
    public func isAttached() async throws -> Bool {
        let path = canonicalPath(imageURL.path)
        return try await Hdiutil.perform { try Hdiutil.isAttachedBlocking(imagePath: path) }
    }

    /// Detaches the image (retrying, then forcing) and deletes its folder. Throws if the image is
    /// still attached afterwards, so a leak fails the test instead of passing silently; the error
    /// lists each detach attempt and what held the volume.
    public func destroy() async throws {
        try await Hdiutil.perform { try self.destroyBlocking() }
    }

    private func destroyBlocking() throws {
        let path = canonicalPath(imageURL.path)
        try Hdiutil.detachBlocking(imagePath: path)
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
    }

    var fileSystemType: String {
        var info = statfs()
        guard statfs(root.path, &info) == 0 else { return "unknown" }
        return withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
