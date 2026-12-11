import Darwin
import Foundation

/// Whether the agent may read a folder: the first read of a folder macOS protects (Desktop,
/// Documents, Downloads, and folders inside them) shows the privacy dialog, and the read waits until
/// the user answers (measured: 33 s while the dialog was open). It runs on its own queue so the
/// store's queue, which every folder's captures share, never waits for a dialog.
enum FolderAccess {
    enum Answer: Equatable {
        case readable
        /// macOS's privacy settings refuse it (`EPERM`): the user said Don't Allow, or never answered.
        case deniedByPrivacy
        /// The folder's own permissions refuse it (`EACCES`).
        case deniedByPermissions
    }

    private static let queue = DispatchQueue(label: "UndoKit.FolderAccess")

    /// Opens the folder for reading. Errors other than `EPERM` and `EACCES` are thrown: unknown is
    /// not "readable".
    static func check(_ path: String) async throws -> Answer {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                if fd >= 0 {
                    close(fd)
                    continuation.resume(returning: .readable)
                } else if errno == EPERM {
                    continuation.resume(returning: .deniedByPrivacy)
                } else if errno == EACCES {
                    continuation.resume(returning: .deniedByPermissions)
                } else {
                    continuation.resume(throwing: StoreFiles.Problem.system("open", path: path, errno: errno))
                }
            }
        }
    }

    static func canRead(_ path: String) async throws -> Bool {
        try await check(path) == .readable
    }

    /// What to tell the user when macOS refused: where to allow it.
    static func privacyRefusal(_ path: String, home: String) -> String {
        let shown = path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
        for (name, setting) in [("Desktop", "Desktop Folder"), ("Documents", "Documents Folder"),
                                ("Downloads", "Downloads Folder")]
        where path == home + "/" + name || path.hasPrefix(home + "/" + name + "/") {
            return "macOS did not allow AgentUndo to read \(shown). To allow it: System Settings → Privacy & Security → Files & Folders → AgentUndo → turn on \(setting)."
        }
        return "macOS did not allow AgentUndo to read \(shown). To allow it: System Settings → Privacy & Security → Full Disk Access → turn on AgentUndo."
    }
}
