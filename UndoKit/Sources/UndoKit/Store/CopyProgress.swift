import Foundation
import os

/// Progress of a long store operation (a baseline), read while it runs: the copier updates it from
/// the store's queue, and readers never wait for the store.
public final class CopyProgress: Sendable {
    public enum Phase: String, Sendable {
        /// Checking the folder (and whether macOS lets AgentUndo read it).
        case checking
        /// macOS is showing the privacy dialog for the folder and waits for the user.
        case waitingForPermission = "waiting_for_permission"
        /// Copying files.
        case copying
        /// Recording the snapshot.
        case recording
    }

    public struct State: Sendable, Equatable {
        public var phase: Phase
        public var files: Int
        public var bytes: Int64
        public var startedAt: Date
    }

    private let state: OSAllocatedUnfairLock<State>

    public init(now: Date = Date()) {
        state = OSAllocatedUnfairLock(initialState: State(phase: .checking, files: 0, bytes: 0, startedAt: now))
    }

    public var current: State { state.withLock { $0 } }

    public func set(_ phase: Phase) { state.withLock { $0.phase = phase } }

    func copied(bytes: Int64) {
        state.withLock {
            $0.phase = .copying
            $0.files += 1
            $0.bytes += bytes
        }
    }
}
