import Darwin
import Foundation

/// One agent per data folder. The agent takes an exclusive `flock` on `<data>/agent.lock` before it
/// opens the history and holds it until it stops (the kernel releases it when the process exits,
/// however it exits). A second agent, or a second engine in one process, finds it held and opens
/// nothing: it would otherwise run the history's startup work beside the first (remove a new
/// history's temporary files while the first builds it, read a database as immutable while the
/// first writes it, delete store files the first still needs).
final class AgentLock: Sendable {
    static let fileName = "agent.lock"

    enum Problem: Error, Equatable, CustomStringConvertible {
        case held
        var description: String { "another AgentUndo agent is running" }
    }

    private let descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }

    deinit { close(descriptor) }

    /// Prepares the data folder (`DataFolder.prepareBlocking`), then takes the lock without
    /// waiting. Throws `Problem.held` if another holder has it. Blocking work: call it off the pool.
    static func acquireBlocking(root: String) throws -> AgentLock {
        try DataFolder.prepareBlocking(root)
        let path = root + "/" + fileName
        let descriptor = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw StoreFiles.Problem.system("open", path: path, errno: errno) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw StoreFiles.Problem.system("fstat", path: path, errno: EFTYPE)
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK { throw Problem.held }
            throw StoreFiles.Problem.system("flock", path: path, errno: code)
        }
        // The holder's process id, for whoever looks at the file; the lock is what counts.
        let text = Array("\(getpid())\n".utf8)
        if ftruncate(descriptor, 0) == 0 { _ = pwrite(descriptor, text, text.count, 0) }
        return AgentLock(descriptor: descriptor)
    }
}
