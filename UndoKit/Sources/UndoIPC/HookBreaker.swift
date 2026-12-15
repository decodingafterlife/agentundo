import Darwin
import Foundation
import os

private let breakerLog = Logger(subsystem: "io.github.decodingafterlife.agentundo.cli", category: "hook-breaker")

/// The hook's circuit breaker: a hung agent must not add 2.25 s to every tool call.
///
/// After `threshold` hook timeouts in a row (no answer within `HookTiming.replyDeadline`), it opens
/// for `openDuration`: hooks spool their checkpoint at once without asking the agent. Once that time
/// has passed the next hook asks again: an answer closes it, another timeout opens it again at once.
/// Only timeouts count: an agent that is not running fails fast, and one that answers (even "not
/// ready") is not hung.
///
/// Its state is a small JSON file next to the spool, shared by every hook process. A change is a
/// read-modify-write under a non-blocking `flock` on a lock file beside it (retried for at most
/// `lockBudget`; the change is skipped rather than waited for), and the file is replaced atomically
/// (written under a temporary name, then renamed), so readers never take a lock. A missing or
/// unreadable file means closed.
public struct HookBreaker: Sendable {
    public static let fileName = "hook-breaker.json"
    static let lockName = "hook-breaker.lock"
    public static let threshold = 3
    public static let openDuration: TimeInterval = 300
    static let lockBudget: Duration = .milliseconds(20)

    public struct State: Codable, Equatable, Sendable {
        public var consecutiveTimeouts: Int
        /// Set once the threshold is reached: hooks spool at once until then.
        public var openUntil: Date?

        public init(consecutiveTimeouts: Int = 0, openUntil: Date? = nil) {
            self.consecutiveTimeouts = consecutiveTimeouts
            self.openUntil = openUntil
        }

        enum CodingKeys: String, CodingKey {
            case consecutiveTimeouts = "consecutive_timeouts"
            case openUntil = "open_until"
        }

        public static let closed = State()

        public func isOpen(at now: Date) -> Bool { openUntil.map { now < $0 } ?? false }
    }

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    private var stateURL: URL { directory.appendingPathComponent(Self.fileName) }

    /// The current state; closed if there is no file or it cannot be read.
    public func read() -> State {
        guard let data = Self.readSmallFile(stateURL.path),
              let state = try? JSONDecoder.breaker.decode(State.self, from: data) else { return .closed }
        return state
    }

    /// Whether hooks should skip the agent now.
    public func isOpen(at now: Date) -> Bool { read().isOpen(at: now) }

    /// A hook got no answer in time. Returns the new state (nil if it could not be saved).
    @discardableResult
    public func recordTimeout(at now: Date) -> State? {
        update { state in
            state.consecutiveTimeouts += 1
            if state.consecutiveTimeouts >= Self.threshold {
                state.openUntil = now.addingTimeInterval(Self.openDuration)
            }
        }
    }

    /// The agent answered: closed. Writes nothing if it already was.
    @discardableResult
    public func recordAnswer() -> State? {
        guard read() != .closed else { return .closed }
        return update { $0 = .closed }
    }

    private func update(_ change: (inout State) -> Void) -> State? {
        let lockPath = directory.appendingPathComponent(Self.lockName).path
        if mkdir(directory.path, 0o700) != 0 && errno != EEXIST {
            breakerLog.error("breaker directory not created: \(errno, privacy: .public)")
            return nil
        }
        let lock = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else {
            breakerLog.error("breaker lock not opened: \(errno, privacy: .public)")
            return nil
        }
        defer { close(lock) }
        let giveUp = ContinuousClock.now + Self.lockBudget
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, ContinuousClock.now < giveUp else {
                breakerLog.notice("breaker busy; change skipped")
                return nil
            }
            usleep(1_000)
        }
        defer { flock(lock, LOCK_UN) }
        var state = read()
        change(&state)
        guard let data = try? JSONEncoder.breaker.encode(state) else { return nil }
        let temporary = directory.appendingPathComponent(".\(Self.fileName).\(UUID().uuidString)").path
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        close(fd)
        guard written == data.count, rename(temporary, stateURL.path) == 0 else {
            unlink(temporary)
            breakerLog.error("breaker state not saved: \(errno, privacy: .public)")
            return nil
        }
        return state
    }

    /// At most 4 KB of a regular file, never following a symlink.
    private static func readSmallFile(_ path: String) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 4_096 else { return nil }
        var buffer = [UInt8](repeating: 0, count: Int(info.st_size))
        guard Darwin.read(fd, &buffer, buffer.count) == buffer.count else { return nil }
        return Data(buffer)
    }
}

private extension JSONEncoder {
    static var breaker: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = .sortedKeys
        return encoder
    }
}

private extension JSONDecoder {
    static var breaker: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}
