import Foundation
import os
import UndoKit

/// A file event source the test drives: it delivers only the events the test sends, with the flags
/// the test chooses, so tests can drop, coalesce or reorder events, which real FSEvents cannot be
/// made to do on demand. The disk changes are real; only their reporting is scripted.
///
/// Like FSEvents, a new subscription first gets the recorded history after its start ID (events
/// added with `record`), then an event with `historyDone`, then live events from `send`.
public final class ScriptedEventSource: FileEventSource {
    private struct Subscriber {
        var path: String
        var since: UInt64
        var continuation: AsyncStream<FileEventDelivery>.Continuation
    }

    private struct State {
        var currentID: UInt64 = 1_000
        var deviceUUID: String? = "SCRIPTED-VOLUME"
        var subscribers: [Int: Subscriber] = [:]
        var nextSubscriber = 0
        /// Every subscription made: the folder path and the event ID it started after.
        var subscriptions: [(path: String, since: UInt64)] = []
        /// Events that "happened" while nothing was subscribed, replayed to the next subscription
        /// that starts before them.
        var history: [FileEvent] = []
        /// Flushes accepted but never completed, as when a marker's event is slow to arrive.
        var withholdFlushes = false
        var onNextWithheldFlush: (@Sendable () -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// The volume UUID reported for every path (nil: a volume without FSEvents history).
    public var deviceUUID: String? {
        get { state.withLock { $0.deviceUUID } }
        set { state.withLock { $0.deviceUUID = newValue } }
    }

    /// The current event ID reported.
    public var currentID: UInt64 {
        get { state.withLock { $0.currentID } }
        set { state.withLock { $0.currentID = newValue } }
    }

    /// When true, flushes are accepted but `.flushed` never comes (a marker that does not arrive).
    public var withholdFlushes: Bool {
        get { state.withLock { $0.withholdFlushes } }
        set { state.withLock { $0.withholdFlushes = newValue } }
    }

    /// The subscriptions made so far: folder path and the event ID each started after.
    /// Runs once, when the next flush is withheld, right after its marker file was made: a change
    /// made there is after the marker and comes while the marker is awaited, with no sleep to race.
    public func onNextWithheldFlush(_ action: @escaping @Sendable () -> Void) {
        state.withLock { $0.onNextWithheldFlush = action }
    }

    public var subscriptions: [(path: String, since: UInt64)] {
        state.withLock { $0.subscriptions }
    }

    /// Delivers `events` (paths absolute) to the subscriptions watching them. Events given without
    /// an ID get the next ID; the current ID advances past them.
    public func send(_ events: [FileEvent]) {
        state.withLock { state in
            var numbered: [FileEvent] = []
            for var event in events {
                if event.id == 0 {
                    state.currentID += 1
                    event.id = state.currentID
                } else {
                    state.currentID = max(state.currentID, event.id)
                }
                numbered.append(event)
            }
            for subscriber in state.subscribers.values {
                let mine = numbered.filter { $0.path == subscriber.path || $0.path.hasPrefix(subscriber.path + "/") }
                if !mine.isEmpty { subscriber.continuation.yield(.events(mine)) }
            }
        }
    }

    /// Records events as having happened while nothing was watching (numbered like `send`): the next
    /// subscription starting before them replays them.
    public func record(_ flags: FileEventFlags, folder: String, _ paths: [String]) {
        state.withLock { state in
            for path in paths {
                state.currentID += 1
                state.history.append(FileEvent(path: path.isEmpty ? folder : folder + "/" + path, flags: flags,
                                               id: state.currentID))
            }
        }
    }

    /// Sends one event for each path below `folder` with the given flags.
    public func send(_ flags: FileEventFlags, folder: String, _ paths: [String], inode: UInt64? = nil) {
        send(paths.map { FileEvent(path: $0.isEmpty ? folder : folder + "/" + $0, flags: flags, id: 0, inode: inode) })
    }

    public func subscribe(to path: String, since: UInt64, markers: String) throws -> FileEventSubscription {
        let (deliveries, continuation) = AsyncStream.makeStream(of: FileEventDelivery.self)
        let key = state.withLock { state in
            let key = state.nextSubscriber
            state.nextSubscriber += 1
            state.subscribers[key] = Subscriber(path: path, since: since, continuation: continuation)
            state.subscriptions.append((path, since))
            let replay = state.history.filter {
                $0.id > since && ($0.path == path || $0.path.hasPrefix(path + "/"))
            }
            if !replay.isEmpty { continuation.yield(.events(replay)) }
            continuation.yield(.events([FileEvent(path: path, flags: .historyDone, id: state.currentID)]))
            return key
        }
        let remove: @Sendable () -> Void = { [state] in
            let removed = state.withLock { $0.subscribers.removeValue(forKey: key) }
            removed?.continuation.finish()
        }
        return FileEventSubscription(deliveries: deliveries, flush: { [state] token in
            // The marker counts as no earlier than every event sent so far (its ID is the current one).
            guard let (subscriber, withhold, eventID) = state.withLock({ state -> (Subscriber, Bool, UInt64)? in
                state.subscribers[key].map { ($0, state.withholdFlushes, state.currentID) }
            }) else { return nil }
            // A real marker file, for its change time from the volume's clock, as FSEvents' would be.
            let marker = markers + "/flush-\(UUID().uuidString)"
            let descriptor = open(marker, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { return nil }
            var info = stat()
            let read = fstat(descriptor, &info)
            close(descriptor)
            unlink(marker)
            guard read == 0 else { return nil }
            let created = FileTime(info.st_ctimespec)
            if withhold {
                state.withLock { state in
                    defer { state.onNextWithheldFlush = nil }
                    return state.onNextWithheldFlush
                }?()
                return created
            }
            if case .enqueued = subscriber.continuation.yield(.flushed(token: token, eventID: eventID)) { return created }
            return nil
        }, cancel: remove)
    }

    public func currentEventID() -> UInt64 {
        state.withLock { $0.currentID }
    }

    public func deviceUUID(of path: String) -> String? {
        state.withLock { $0.deviceUUID }
    }
}
