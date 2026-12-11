import Darwin
import Foundation

/// Whether the agent may read a folder: the first read of a folder macOS protects (Desktop,
/// Documents, Downloads, and folders inside them) shows the privacy dialog, and the read waits until
/// the user answers (measured: 33 s while the dialog was open). It runs on its own queue so the
/// store's queue, which every folder's captures share, never waits for a dialog.
enum FolderAccess {
    private static let queue = DispatchQueue(label: "UndoKit.FolderAccess")

    /// True if the folder can be opened for reading; false if macOS (privacy settings) or its
    /// permissions refuse (`EPERM`, `EACCES`). Other errors are thrown: unknown is not "readable".
    static func canRead(_ path: String) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                if fd >= 0 {
                    close(fd)
                    continuation.resume(returning: true)
                } else if errno == EPERM || errno == EACCES {
                    continuation.resume(returning: false)
                } else {
                    continuation.resume(throwing: StoreFiles.Problem.system("open", path: path, errno: errno))
                }
            }
        }
    }
}
