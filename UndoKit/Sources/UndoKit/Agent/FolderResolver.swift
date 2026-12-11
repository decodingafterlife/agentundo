import Darwin
import Foundation

/// Finds the watched folder holding an absolute path, and the path relative to it.
///
/// First as the folder's volume compares names (`PathKey`), so case and Unicode form do not matter;
/// then, for a path spelled differently from the stored folder path (`/tmp` and `/private/tmp`, a
/// symlink above the folder), by walking up the path to a directory with the device and inode of a
/// watched folder. Only `stat` is used: nothing is opened, so no privacy dialog appears. The part
/// below the folder keeps the bytes it was given; the last component is never followed.
enum FolderResolver {
    enum Problem: Error, Equatable {
        case notAbsolute(String)
        /// `..` in a path sent to the agent (the CLI resolves it first).
        case parentComponent(String)
    }

    private static let queue = DispatchQueue(label: "UndoKit.FolderResolver")

    static func resolve(_ path: String, in folders: [Folder]) async throws -> (folder: Folder, relativePath: String)? {
        guard path.hasPrefix("/") else { throw Problem.notAbsolute(path) }
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            .filter { $0 != "." }
        if components.contains("..") { throw Problem.parentComponent(path) }
        let normalized = "/" + components.joined(separator: "/")
        if let folder = try Folder.innermost(containing: normalized, in: folders) {
            let depth = folder.path.split(separator: "/", omittingEmptySubsequences: true).count
            return (folder, components.dropFirst(depth).joined(separator: "/"))
        }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try resolveByIdentityBlocking(components, in: folders) })
            }
        }
    }

    private static func resolveByIdentityBlocking(_ components: [String], in folders: [Folder])
        throws -> (folder: Folder, relativePath: String)?
    {
        var roots: [(identity: FileIdentity, folder: Folder)] = []
        var info = stat()
        for folder in folders {
            if stat(folder.path, &info) == 0 {
                roots.append((FileIdentity(info), folder))
            } else if errno != ENOENT && errno != ENOTDIR {
                throw StoreFiles.Problem.system("stat", path: folder.path, errno: errno)
            }
        }
        // Deepest first: the innermost watched folder wins. Only the directories above the last
        // component are examined, so the item itself (perhaps a symlink) is never followed, except
        // when the whole path is a watched folder's own spelling.
        for depth in stride(from: components.count, through: 1, by: -1) {
            let prefix = "/" + components[0..<depth].joined(separator: "/")
            guard stat(prefix, &info) == 0 else {
                if errno == ENOENT || errno == ENOTDIR { continue }
                throw StoreFiles.Problem.system("stat", path: prefix, errno: errno)
            }
            if depth == components.count, !isDirectory(info) { continue }
            if let match = roots.first(where: { $0.identity == FileIdentity(info) }) {
                return (match.folder, components[depth...].joined(separator: "/"))
            }
        }
        return nil
    }

    private static func isDirectory(_ info: stat) -> Bool { info.st_mode & S_IFMT == S_IFDIR }
}
