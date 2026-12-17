import Darwin
import Foundation
import os
import UndoIPC

private let watcherRestoreLog = Logger(subsystem: "io.github.decodingafterlife.undokit", category: "watcher")

/// Hooks for tests only: stop at chosen points.
package struct WatcherTestHooks: Sendable {
    /// Called before a batch's paths are captured.
    package var beforeCapture: (@Sendable (_ paths: [String]) -> Void)?

    package init(beforeCapture: (@Sendable ([String]) -> Void)? = nil) {
        self.beforeCapture = beforeCapture
    }
}

/// Watches folders with FSEvents and records their changes through the snapshot store.
///
/// - Events are collected per folder (`WatchBatch`) and recorded once they settle: after
///   `quiet` without events, at most `maximumDelay` after the first one, and with both halves of a
///   rename in the same capture. `flush(folder:)` records every change made before it at once;
///   `checkpoint` records a point that includes every change made before its marker and none
///   made after it.
/// - The last event ID whose changes are recorded is saved with each snapshot. After a restart,
///   watching resumes from it when the volume's FSEvents UUID is unchanged and the ID is not newer
///   than the current one; FSEvents then replays what changed meanwhile (recorded with trigger
///   `rescan`). Otherwise, and when events were dropped or IDs wrapped, the whole folder is compared
///   with its history (`SnapshotStore.rescan`). A volume without an FSEvents UUID keeps no history:
///   events from before a subscription are never replayed there, so it is always rescanned.
/// - A folder gone from its path is marked missing (an alert, its history kept, nothing recorded as
///   deleted) and looked for again regularly; a different folder at the path is never taken for it.
/// - A capture that fails keeps its changes and is retried later; nothing is dropped.
/// - Each folder is on its own: one that cannot be started, read or recorded gets its own status and
///   retries, and never stops the others.
/// - A folder macOS does not let the agent read (privacy settings, or its permissions) is marked
///   `accessDenied` (an alert, nothing recorded, never taken for deleted) and checked again. The
///   check runs on its own queue: the first read of a protected folder waits for the user to answer
///   the privacy dialog, and the store's queue must not wait with it.
public actor Watcher {
    public enum State: Sendable, Equatable {
        case watching
        case paused
        /// The folder is not at its path. Its history is kept.
        case missing
        /// Another folder is at the path. It is not watched in its place.
        case replaced
        /// macOS refuses to let the agent read the folder (privacy settings or permissions).
        case accessDenied
        /// Recording failed; it is retried.
        case failing(String)
    }

    public struct Status: Sendable, Equatable {
        public var state: State
        /// Whole-folder comparisons (restarts without usable history, dropped events).
        public var fullRescans = 0
        /// Starts that resumed from the saved event ID.
        public var resumes = 0
        /// Captures of changed paths.
        public var captures = 0
        /// The folder's event stream has just started and its first marker has not come yet (nor
        /// its wait passed): reported as starting (`warmUp`).
        public var warmingUp = false
    }

    public let store: SnapshotStore
    private let source: any FileEventSource
    private let timing: WatchTiming
    private let hooks: WatcherTestHooks
    private var watches: [FolderID: FolderWatch] = [:]
    private var failureHandler: (@Sendable (any Error) async -> Void)?
    private var nextFlushToken: UInt64 = 0
    private var flushWaiters: [UInt64: FlushWaiter] = [:]
    /// Reviews waiting for a pending checkpoint's marker to be created, by its token.
    private var startWaiters: [UInt64: [CheckedContinuation<Void, Never>]] = [:]
    private var recordWaiters: [UInt64: RecordWaiter] = [:]
    /// Folders with an operation running (see `takeTurn`), and those waiting for their turn.
    private var busyFolders = Set<FolderID>()
    private var turnWaiters: [FolderID: [(UInt64, CheckedContinuation<Bool, Never>)]] = [:]

    /// A checkpoint being recorded (see `checkpoint`).
    private struct PendingCheckpoint {
        /// Its marker's flush token, and the marker's event ID once it has come.
        var token: UInt64
        var deadline: ContinuousClock.Instant
        /// Its marker file's change time, from the file system's clock (the one watched items' change
        /// times use): an item whose change time is not earlier may have changed after the marker.
        /// Nil until the marker is created; zero if it could not be (then nothing counts as earlier).
        var startedAt: FileTime?
        var marker: UInt64?
        /// Events received since it started that may be later than its marker: all of them until the
        /// marker comes, then those after it. They join the batch once it is recorded.
        var withheld: [FileEvent] = []
        /// Paths with events after the marker, by path key (their changes may be ours: our clones).
        var later: [String: String] = [:]
        /// Events after the marker that cannot be tied to paths (events lost): every deletion a
        /// capture finds may be later than the marker.
        var laterUnknown = false
        /// Paths captures leave alone until it is recorded, by path key, each with everything below
        /// it: a capture found them changed after the marker. It shows them at their version recorded
        /// before it, and lists them.
        var heldBack: [String: String] = [:]
        /// Why each held-back path (by path key) was held back.
        var reasons: [String: Set<ApproximateReason>] = [:]
        /// The newest review marker's event ID.
        var lastMarker: UInt64 = 0
    }

    /// A flush waiting for its marker; resumed with the marker's event ID, or nil if it did not come.
    private struct FlushWaiter {
        var folder: FolderID
        var continuation: CheckedContinuation<UInt64?, Never>
        var timer: Task<Void, Never>?
    }

    /// A flush waiting for the folder's changes to be recorded through an event ID, and by the
    /// capture numbered `take` (see `FolderWatch.takes`). Resumed with true once they are, false at
    /// its deadline or when the folder stops being watched (or goes missing, or unreadable), and with
    /// an error when a capture fails.
    private struct RecordWaiter {
        var folder: FolderID
        var through: UInt64
        var take: UInt64
        var continuation: CheckedContinuation<Bool, any Error>
        var timer: Task<Void, Never>?
    }

    private struct FolderWatch {
        var folder: Folder
        var batch: WatchBatch
        var status: Status
        var subscription: FileEventSubscription?
        var pump: Task<Void, Never>?
        var timer: Task<Void, Never>?
        var recheck: Task<Void, Never>?
        var capture: Task<Void, Never>?
        /// The highest event ID delivered for the folder (events and flush markers). Events of one
        /// volume arrive in order, so everything up to it has been received.
        var receivedThrough: UInt64 = 0
        /// The highest event ID whose changes, and every earlier one's, are recorded.
        var recordedThrough: UInt64 = 0
        /// What `receivedThrough` was when the running capture took the batch: recorded once it
        /// succeeds.
        var captureThrough: UInt64 = 0
        /// Captures started so far (the running one is number `takes`), and the number of the last
        /// one that succeeded. A batch can hold work no event ID stands for (a rescan requested at
        /// start or after a restart, a check of the folder itself): a flush also waits for the
        /// capture that takes the batch as it is.
        var takes: UInt64 = 0
        var recordedTakes: UInt64 = 0
        /// What the running capture took.
        var runningFlush: WatchFlush?
        var checkpoint: PendingCheckpoint?
        var failures = 0
        /// Nothing was recorded for the folder yet (its baseline was interrupted): the first full
        /// rescan records a baseline.
        var needsBaseline = false
        /// A capture failed because the disk is full and the history could not take the
        /// `capture_failed` alert then: it is raised after the next capture that succeeds.
        var captureAlertPending = false
    }

    public init(store: SnapshotStore, source: any FileEventSource = FSEventsSource(), timing: WatchTiming = .standard) {
        self.init(store: store, source: source, timing: timing, hooks: WatcherTestHooks())
    }

    package init(store: SnapshotStore, source: any FileEventSource, timing: WatchTiming, hooks: WatcherTestHooks) {
        self.store = store
        self.source = source
        self.timing = timing
        self.hooks = hooks
    }

    private var journal: Journal { store.journal }

    // MARK: Starting and stopping

    /// Starts watching every recorded folder: resumes from its saved event ID where possible,
    /// rescans it otherwise. A folder that fails to start is marked failing and retried; the others
    /// start regardless. Throws only if the folder list cannot be read.
    public func start() async throws {
        var started: [FolderID] = []
        for folder in try await journal.folders() where watches[folder.id] == nil {
            do {
                try await startWatching(folder, isNew: false, warm: false)
                started.append(folder.id)
            } catch {
                watcherLog.error("a watched folder could not be started: \(String(describing: error), privacy: .public)")
                await reportFailure(error)
                markStartFailed(folder, error)
            }
        }
        // Every stream warms up at once: their waits overlap.
        await withTaskGroup(of: Void.self) { group in
            for id in started { group.addTask { await self.warmUp(id) } }
        }
    }

    /// Called with every error recording or watching runs into (after the watcher's own handling),
    /// so the agent can tell a damaged database from a folder problem.
    public func setFailureHandler(_ handler: @escaping @Sendable (any Error) async -> Void) {
        failureHandler = handler
    }

    private func reportFailure(_ error: any Error) async {
        await failureHandler?(error)
    }

    /// Every watched folder's status.
    public func statuses() -> [FolderID: Status] {
        watches.mapValues(\.status)
    }

    /// Keeps a failed folder's status without starting another retry loop (one is running).
    private func markStartFailedStatus(_ folder: Folder, _ error: any Error) {
        let retry = watches[folder.id]?.recheck
        markStartFailed(folder, error, retrying: false)
        watches[folder.id]?.recheck = retry
    }

    private func markStartFailed(_ folder: Folder, _ error: any Error, retrying: Bool = true) {
        if watches[folder.id] == nil {
            // Only the status and the retry are needed until it starts; rules that do not parse
            // (the start failed on them) are replaced by none for that.
            guard let rules = (try? IgnoreRules(folder.ignoreRules, caseSensitive: folder.caseSensitive))
                    ?? (try? IgnoreRules("", caseSensitive: folder.caseSensitive)) else { return }
            watches[folder.id] = FolderWatch(folder: folder, batch: WatchBatch(folderPath: folder.path, rules: rules,
                                                                                timing: timing),
                                             status: Status(state: .watching))
        }
        stopStream(folder.id)
        watches[folder.id]?.status.state = .failing(String(describing: error))
        guard retrying else { return }
        let delays = timing.retryDelays.isEmpty ? [Duration.seconds(300)] : timing.retryDelays
        watches[folder.id]?.recheck = Task { [weak self] in
            for attempt in 0... {
                do { try await Task.sleep(for: delays[min(attempt, delays.count - 1)]) } catch { return }
                guard let self else { return }
                if await self.retryStart(folder.id) { return }
            }
        }
    }

    /// Returns true when the folder is watched again (or no longer needs retrying).
    private func retryStart(_ id: FolderID) async -> Bool {
        guard watches[id] != nil else { return true }
        do {
            guard let folder = try await journal.folder(id), folder.unwatchedAt == nil else {
                watches[id] = nil
                return true
            }
            watches[id] = nil
            try await startWatching(folder, isNew: false)
            return true
        } catch {
            watcherLog.error("a watched folder still cannot be started: \(String(describing: error), privacy: .public)")
            await reportFailure(error)
            if let folder = try? await journal.folder(id) {
                markStartFailedStatus(folder, error)
            }
            return false
        }
    }

    /// Starts watching a new folder: checks it, takes its baseline and watches it from the event
    /// read before the baseline started, so changes made during the baseline are recorded too.
    public func watch(_ path: String, progress: CopyProgress? = nil) async throws
        -> (folder: Folder, baseline: CaptureResult)
    {
        let eventID = source.currentEventID()
        let folder: Folder, baseline: CaptureResult
        do {
            (folder, baseline) = try await store.watch(path, eventID: eventID, progress: progress)
        } catch let failed as BaselineFailed {
            // Added but not copied (a full disk): watched from now on, so its first full rescan
            // records the baseline, retried until it succeeds. Never left listed but unwatched.
            if watches[failed.folder.id] == nil, let recorded = try await journal.folder(failed.folder.id) {
                try await startWatching(recorded, isNew: false)
                let diskFull = DiskFull.matches(failed.underlying)
                if watches[recorded.id]?.status.state == .watching {
                    watches[recorded.id]?.status.state = .failing(
                        diskFull ? "the disk is full: \(failed.underlying)" : String(describing: failed.underlying))
                }
                if diskFull { await raiseCaptureFailed(recorded.id) }
            }
            throw failed
        }
        guard let recorded = try await journal.folder(folder.id) else { throw SnapshotStore.Problem.unknownFolder(folder.id) }
        try await startWatching(recorded, isNew: true)
        return (recorded, baseline)
    }

    /// Records every pending change, then stops watching. The agent calls `Journal.endRun` after it.
    /// With a `deadline`, folders not flushed by then are left: the next start finds their changes by
    /// replay or rescan (their saved event IDs predate them). Without `flush` (the database is
    /// damaged), nothing is recorded.
    public func stop(deadline: Duration? = nil, flush shouldFlush: Bool = true) async {
        if shouldFlush { await flushAll(deadline: deadline) }
        for id in Array(watches.keys) { stopWatching(id) }
        watches = [:]
    }

    /// Records every folder's pending changes, giving up after `deadline` (before sleep and stop).
    public func flushAll(deadline: Duration? = nil) async {
        let ids = watches.keys.sorted()
        // All markers at once: their waits overlap, and the store records one folder at a time anyway.
        let work = Task {
            await withTaskGroup(of: Void.self) { group in
                for id in ids {
                    group.addTask {
                        do { try await self.flush(folder: id, deadline: deadline) } catch {
                            // Not recorded now: found later by replay or rescan.
                            watcherLog.error("pending changes not recorded: \(String(describing: error), privacy: .public)")
                        }
                    }
                }
            }
        }
        guard let deadline else { return await work.value }
        let timer = Task { try? await Task.sleep(for: deadline) }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await work.value }
            group.addTask { await timer.value }
            await group.next()
            timer.cancel()
            group.cancelAll()
        }
    }

    /// Stops watching a folder and lets its history expire (`SnapshotStore.unwatch`); its pending
    /// changes are recorded first.
    @discardableResult
    public func unwatch(folder id: FolderID) async throws -> Date {
        if watches[id] != nil {
            _ = await takeTurn(id, until: nil)
            defer { endTurn(id) }
            if watches[id] != nil {
                do { _ = try await flushNow(id, markerWait: nil, deadline: nil) } catch {
                    watcherLog.error("pending changes not recorded at unwatch: \(String(describing: error), privacy: .public)")
                }
                stopWatching(id)
                if let folder = watches[id]?.folder { await removeMarkers(of: folder) }
                watches[id] = nil
            }
        }
        return try await store.unwatch(folder: id)
    }

    // MARK: Taking turns

    /// Flushes, checkpoints, restores and ignore-rule changes of one folder run one at a time: a
    /// checkpoint must not see another operation record what it holds back. Returns false if
    /// `deadline` passed first (the caller then has no turn and must not call `endTurn`).
    private func takeTurn(_ id: FolderID, until deadline: ContinuousClock.Instant?) async -> Bool {
        guard busyFolders.contains(id) else {
            busyFolders.insert(id)
            return true
        }
        nextFlushToken += 1
        let token = nextFlushToken
        return await withCheckedContinuation { continuation in
            turnWaiters[id, default: []].append((token, continuation))
            guard let deadline else { return }
            Task { [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                await self?.turnTimedOut(id, token)
            }
        }
    }

    private func endTurn(_ id: FolderID) {
        if var waiting = turnWaiters[id], !waiting.isEmpty {
            let next = waiting.removeFirst()
            turnWaiters[id] = waiting.isEmpty ? nil : waiting
            next.1.resume(returning: true)  // the turn passes on; the folder stays busy
        } else {
            busyFolders.remove(id)
        }
    }

    private func turnTimedOut(_ id: FolderID, _ token: UInt64) {
        guard let index = turnWaiters[id]?.firstIndex(where: { $0.0 == token }) else { return }
        let waiter = turnWaiters[id]!.remove(at: index)
        if turnWaiters[id]?.isEmpty == true { turnWaiters[id] = nil }
        waiter.1.resume(returning: false)
    }

    // MARK: Flushing

    /// Records the folder's changes now, and returns once every change made before the call is
    /// recorded. First a marker goes through the folder's event stream: the marker's event comes
    /// after every earlier event. Then the flush waits until the folder is recorded through the
    /// marker's event ID, whoever starts the captures that do it (a capture already running, the
    /// watcher's timer, or this flush when nothing else will). Changes made after the marker may be
    /// recorded too: use `checkpoint` for a point in the history that must not include them.
    ///
    /// The marker is waited for at most `markerWait` (`WatchTiming.flushWait` if nil), the whole
    /// flush at most `deadline` (`WatchTiming.flushDeadline` if nil). Returns true only if the marker
    /// arrived and everything before it was recorded in time. Otherwise (no marker, the deadline
    /// passed, the folder not streaming, gone or unreadable) it returns false and the last changes
    /// come in a later snapshot. Throws `WatchFailure` when a capture fails meanwhile.
    @discardableResult
    public func flush(folder id: FolderID, markerWait: Duration? = nil, deadline limit: Duration? = nil) async throws -> Bool {
        guard watches[id] != nil else { throw SnapshotStore.Problem.unknownFolder(id) }
        let deadline = ContinuousClock.now + (limit ?? timing.flushDeadline)
        guard await takeTurn(id, until: deadline) else { return false }
        defer { endTurn(id) }
        return try await flushNow(id, markerWait: markerWait, deadline: deadline)
    }

    /// `flush`, with the folder's turn already taken.
    private func flushNow(_ id: FolderID, markerWait: Duration?, deadline: ContinuousClock.Instant?) async throws -> Bool {
        guard let watch = watches[id] else { throw SnapshotStore.Problem.unknownFolder(id) }
        let deadline = deadline ?? ContinuousClock.now + timing.flushDeadline
        var marker: UInt64?
        if let subscription = watch.subscription {
            nextFlushToken += 1
            marker = await sendMarker(id, token: nextFlushToken, subscription: subscription,
                                      wait: min(deadline - .now, markerWait ?? timing.flushWait))
        }
        guard let current = watches[id] else { return false }
        // Without the marker, record at least what has arrived; the flush is then not complete.
        let recorded = try await waitUntilRecorded(id, through: marker ?? current.receivedThrough, deadline: deadline)
        return marker != nil && recorded
    }

    /// Sends a marker through the folder's event stream and waits for it, at most `wait`. Returns its
    /// event ID: every event before it has been received. Nil if it did not come.
    private func sendMarker(_ id: FolderID, token: UInt64, subscription: FileEventSubscription, wait: Duration) async
        -> UInt64?
    {
        guard wait > .zero else { return nil }
        return await withCheckedContinuation { continuation in
            let timer = Task { [weak self] in
                do { try await Task.sleep(for: wait) } catch { return }  // cancelled: the marker came
                await self?.flushTimedOut(token)
            }
            flushWaiters[token] = FlushWaiter(folder: id, continuation: continuation, timer: timer)
            eventFlushQueue.async {
                let created = subscription.flushBlocking(token: token)
                Task {
                    await self.markerCreated(id, token: token, at: created ?? FileTime(seconds: 0, nanoseconds: 0))
                    if created == nil { await self.finishFlush(token, eventID: nil) }
                }
            }
        }
    }

    // MARK: Checkpoints

    /// Records a checkpoint: a point in the folder's history that includes every change whose event
    /// precedes the checkpoint's marker, and never a change made after it.
    ///
    /// From the start, events are held aside; when the marker comes, those before it join the batch
    /// and later ones wait until the checkpoint is recorded. Every capture whose copy ends while the
    /// checkpoint is pending is reviewed before it is recorded (`review`): what changed after the
    /// checkpoint began (by change time, or for a deletion by its event) is held back, and the
    /// capture is made again without it. Once everything before the marker is recorded, the
    /// checkpoint is recorded (database only, before any other capture of the folder), then what was
    /// held aside and back is recorded after it.
    ///
    /// The marker is waited for at most `markerWait` (`WatchTiming.flushWait` if nil), the whole
    /// checkpoint at most `deadline` (`WatchTiming.flushDeadline` if nil). Paths held back, and when
    /// the marker did not come or the deadline passed, every path not yet recorded, are listed in
    /// `Snapshot.approximatePaths` and shown at their newest version recorded before it: the
    /// checkpoint is approximate, never later than its marker. A capture still running then records
    /// after the checkpoint.
    public func checkpoint(folder id: FolderID, label: String?, sessionID: String?, agent: String?,
                           promptID: String? = nil, markerWait: Duration? = nil, deadline limit: Duration? = nil)
        async throws -> Snapshot
    {
        let deadline = ContinuousClock.now + (limit ?? timing.flushDeadline)
        func recordNow(_ paths: [String], _ reason: ApproximateReason) async throws -> Snapshot {
            try await store.recordCheckpoint(folder: id, label: label, sessionID: sessionID, agent: agent,
                                             promptID: promptID, approximate: true, approximatePaths: paths,
                                             approximateReasons: reasons(for: paths, folder: id, otherwise: reason),
                                             approximateReason: paths.isEmpty ? reason : nil)
        }
        guard watches[id] != nil else { return try await recordNow([], .notStreaming) }
        // Another operation on the folder (a long restore) outlasting the deadline: recorded now, before
        // what it records.
        guard await takeTurn(id, until: deadline) else { return try await recordNow(pendingPaths(id), .notStreaming) }
        defer { endTurn(id) }
        // A failing folder is tried again: its cause (a full disk) may be gone. If its capture fails
        // again, the checkpoint is approximate, as for any capture that fails during it.
        let streaming: Bool
        switch watches[id]?.status.state {
        case .watching, .failing: streaming = true
        default: streaming = false
        }
        guard let watch = watches[id], let subscription = watch.subscription, streaming else {
            // Not streaming (paused, missing, unreadable): nothing pending can be told apart.
            return try await recordNow(pendingPaths(id), .notStreaming)
        }
        nextFlushToken += 1
        let token = nextFlushToken
        let receivedBefore = watch.receivedThrough
        watches[id]?.checkpoint = PendingCheckpoint(token: token, deadline: deadline)
        do {
            let marker = await sendMarker(id, token: token, subscription: subscription,
                                          wait: min(deadline - .now, markerWait ?? timing.flushWait))
            // Without the marker, what was pending at the start is still recorded (reviewed like any
            // capture); events since then cannot be told apart and stay aside. The checkpoint is then
            // approximate.
            var complete = false
            do {
                let recorded = try await waitUntilRecorded(id, through: marker ?? receivedBefore, deadline: deadline)
                complete = marker != nil && recorded
            } catch {
                watcherLog.error("a checkpoint's changes were not recorded: \(String(describing: error), privacy: .public)")
            }
            let snapshot: Snapshot
            if complete, let pending = watches[id]?.checkpoint {
                let held = Self.outermostPaths(Array(pending.heldBack.values), caseSensitive: watch.folder.caseSensitive)
                snapshot = try await store.recordCheckpoint(
                    folder: id, label: label, sessionID: sessionID, agent: agent, promptID: promptID,
                    approximate: !held.isEmpty, approximatePaths: held,
                    approximateReasons: reasons(for: held, folder: id, otherwise: .notRecordedInTime))
            } else {
                snapshot = try await recordNow(pendingPaths(id), marker == nil ? .markerTimeout : .notRecordedInTime)
            }
            releaseCheckpoint(id, token)
            return snapshot
        } catch {
            releaseCheckpoint(id, token)
            throw error
        }
    }

    /// Ends a pending checkpoint: what it held back goes into the batch, to be recorded after it.
    /// A marker file was created (or could not be: time zero). Gives a pending checkpoint whose
    /// marker it is its start time, and lets the reviews waiting for it go on.
    private func markerCreated(_ id: FolderID, token: UInt64, at time: FileTime) {
        if var pending = watches[id]?.checkpoint, pending.token == token, pending.startedAt == nil {
            pending.startedAt = time
            watches[id]?.checkpoint = pending
        }
        // Resumed whatever happened meanwhile (stopped watching, recorded): they check again.
        for waiter in startWaiters.removeValue(forKey: token) ?? [] { waiter.resume() }
    }

    /// The pending checkpoint's start time, once its marker is created. If the marker is not created
    /// by its wait (a stuck queue), time zero: everything a capture finds counts as later.
    private func checkpointStart(_ id: FolderID) async -> FileTime? {
        guard let pending = watches[id]?.checkpoint else { return nil }
        if let time = pending.startedAt { return time }
        let token = pending.token
        let timer = Task { [weak self, timing] in
            do { try await Task.sleep(for: min(pending.deadline - .now, timing.flushWait)) } catch { return }
            await self?.markerCreated(id, token: token, at: FileTime(seconds: 0, nanoseconds: 0))
        }
        await withCheckedContinuation { startWaiters[token, default: []].append($0) }
        timer.cancel()
        guard let current = watches[id]?.checkpoint, current.token == token else { return nil }
        return current.startedAt
    }

    private func releaseCheckpoint(_ id: FolderID, _ token: UInt64) {
        guard let pending = watches[id]?.checkpoint, pending.token == token else { return }
        for waiter in startWaiters.removeValue(forKey: token) ?? [] { waiter.resume() }
        watches[id]?.checkpoint = nil
        if !pending.heldBack.isEmpty {
            watches[id]?.batch.restore(WatchFlush(paths: Array(pending.heldBack.values)), at: .now)
        }
        if !pending.withheld.isEmpty { add(pending.withheld, to: id) }
        if let watch = watches[id] {
            watches[id]?.receivedThrough = max(watch.receivedThrough, pending.lastMarker)
        }
        scheduleFlush(id)
    }

    /// Paths with changes not recorded yet (the batch, the running capture, what a checkpoint holds),
    /// outermost only and at most 1,000; empty when a whole-folder rescan is pending (they cannot be
    /// named).
    /// Why each listed path is approximate: the reasons recorded for it and everything below it
    /// when it was held back, else `otherwise` (why the checkpoint could not wait for it).
    private func reasons(for paths: [String], folder id: FolderID, otherwise: ApproximateReason)
        -> [String: [ApproximateReason]]
    {
        let recorded = watches[id]?.checkpoint?.reasons ?? [:]
        let caseSensitive = watches[id]?.folder.caseSensitive ?? false
        var result: [String: [ApproximateReason]] = [:]
        for path in paths {
            var found = Set<ApproximateReason>()
            if let key = try? PathKey.key(for: path, caseSensitive: caseSensitive) {
                for (held, why) in recorded where held == key || held.hasPrefix(key + "/") { found.formUnion(why) }
            }
            result[path] = found.isEmpty ? [otherwise] : found.sorted()
        }
        return result
    }

    /// Records why a review holds a path back.
    private func noteHeldBack(_ id: FolderID, _ path: String, _ reason: ApproximateReason) {
        guard let caseSensitive = watches[id]?.folder.caseSensitive, watches[id]?.checkpoint != nil,
              let key = try? PathKey.key(for: path, caseSensitive: caseSensitive) else { return }
        watches[id]?.checkpoint?.reasons[key, default: []].insert(reason)
    }

    private func pendingPaths(_ id: FolderID) -> [String] {
        guard let watch = watches[id] else { return [] }
        var paths = watch.batch.pendingPaths
        if let running = watch.runningFlush {
            if running.fullRescan != nil { return [] }
            paths += running.paths
        }
        if let pending = watch.checkpoint {
            paths += pending.heldBack.values
            // Before the marker comes, events held aside may be earlier than it.
            if pending.marker == nil { paths += pending.withheld.compactMap { relativePath(of: $0, in: watch) } }
        }
        if watch.batch.needsFullRescan { return [] }
        return Array(Self.outermostPaths(paths, caseSensitive: watch.folder.caseSensitive).prefix(1_000))
    }

    static func outermostPaths(_ paths: [String], caseSensitive: Bool) -> [String] {
        (try? SnapshotStore.outermost(paths.filter { !$0.isEmpty }, caseSensitive: caseSensitive)) ?? paths
    }

    /// The path an event names, relative to the folder, if it is a path a capture would look at
    /// (not the folder itself, not ignored).
    private func relativePath(of event: FileEvent, in watch: FolderWatch) -> String? {
        let root = watch.folder.path.count > 1 && watch.folder.path.hasSuffix("/") ? String(watch.folder.path.dropLast()) : watch.folder.path
        guard event.path.hasPrefix(root + "/") else { return nil }
        var relative = String(event.path.dropFirst(root.count + 1))
        while relative.hasSuffix("/") { relative.removeLast() }
        guard !relative.isEmpty else { return nil }
        if (try? watch.batch.rules.isIgnored(relative, isDirectory: event.flags.contains(.itemIsDir))) == true { return nil }
        return relative
    }

    /// Events received while a checkpoint is pending. Before its marker has come, they wait aside
    /// (sorted out when it comes); after it, they are later than the marker: their paths are held.
    private func withhold(_ events: [FileEvent], folder id: FolderID) {
        guard var pending = watches[id]?.checkpoint, let watch = watches[id] else { return }
        pending.withheld += events
        if pending.marker != nil { noteLater(events, in: &pending, watch: watch) }
        watches[id]?.checkpoint = pending
    }

    private func noteLater(_ events: [FileEvent], in pending: inout PendingCheckpoint, watch: FolderWatch) {
        for event in events where !event.flags.contains(.historyDone) {
            let root = watch.folder.path.count > 1 && watch.folder.path.hasSuffix("/") ? String(watch.folder.path.dropLast()) : watch.folder.path
            let lost: FileEventFlags = [.userDropped, .kernelDropped, .eventIDsWrapped, .rootChanged]
            if !event.flags.isDisjoint(with: lost) || (event.path == root && event.flags.contains(.mustScanSubDirs))
                || (event.path != root && !event.path.hasPrefix(root + "/")) {
                pending.laterUnknown = true  // which paths changed cannot be told
                continue
            }
            guard let relative = relativePath(of: event, in: watch),
                  let key = try? PathKey.key(for: relative, caseSensitive: watch.folder.caseSensitive) else { continue }
            pending.later[key] = relative
        }
    }

    /// The checkpoint's marker came: events before it join the batch, later ones stay aside.
    private func checkpointMarkerArrived(_ id: FolderID, _ marker: UInt64) {
        guard var pending = watches[id]?.checkpoint, let watch = watches[id] else { return }
        pending.marker = marker
        let earlier = pending.withheld.filter { $0.id <= marker }
        pending.withheld.removeAll { $0.id <= marker }
        noteLater(pending.withheld, in: &pending, watch: watch)
        watches[id]?.checkpoint = pending
        if !earlier.isEmpty { add(earlier, to: id) }
        if let current = watches[id] {
            watches[id]?.receivedThrough = max(current.receivedThrough, marker)
            if current.batch.isEmpty && current.capture == nil {
                watches[id]?.recordedThrough = max(current.recordedThrough, marker)
            }
        }
    }

    /// Run when a capture's copy is done, before it is recorded, with the entries it is about to
    /// record. If a checkpoint is pending, the copy ended after it started and may hold changes made
    /// after its marker. Returns the paths of those entries (the capture is then made again without
    /// them):
    /// - an item whose change time is not earlier than the checkpoint's start (a change time cannot
    ///   be set, and our own clones of an item leave it as it is). A folder's change time also moves
    ///   when its contents change, and those are checked one by one: the same folder (inode) with
    ///   the same mode and flags is taken as is, only its dates may be later;
    /// - a deletion with an event after the marker (a deletion has no time; a marker sent now comes
    ///   after the events of every deletion this capture found), or every deletion if the marker or
    ///   that marker did not come or events were lost.
    private func review(_ id: FolderID, entries: [CaptureReview.Item]) async -> [String] {
        // Recorded meanwhile: this capture records after the checkpoint.
        guard watches[id]?.checkpoint != nil, let startedAt = await checkpointStart(id),
              let pending = watches[id]?.checkpoint, let watch = watches[id] else { return [] }
        var later: [String] = []
        var deletions: [String] = []
        for item in entries {
            let entry = item.draft
            if entry.kind == .deleted {
                deletions.append(entry.relativePath)
            } else if let ctime = entry.ctime, Self.isEarlier(ctime, than: startedAt) {
                continue  // as it was before the checkpoint began
            } else if entry.kind == .dir, let previous = item.previous, previous.kind == .dir,
                      previous.inode == entry.inode, previous.mode == entry.mode, previous.bsdFlags == entry.bsdFlags {
                continue  // only its contents changed
            } else {
                later.append(entry.relativePath)
                noteHeldBack(id, entry.relativePath, .changedAfterMarker)
            }
        }
        guard !deletions.isEmpty else { return later }
        var reviewed: UInt64?
        if let subscription = watch.subscription {
            nextFlushToken += 1
            reviewed = await sendMarker(id, token: nextFlushToken, subscription: subscription,
                                        wait: min(pending.deadline - .now, timing.flushWait))
        }
        // Recorded meanwhile: this capture records after the checkpoint.
        guard let current = watches[id]?.checkpoint, current.token == pending.token else { return [] }
        guard reviewed != nil, current.marker != nil, !current.laterUnknown else {
            let reason: ApproximateReason = reviewed == nil || current.marker == nil ? .markerTimeout : .eventsLost
            for path in deletions { noteHeldBack(id, path, reason) }
            return later + deletions
        }
        // An item deleted after the marker has an event of its own (or one below it, for a folder).
        // An event on a folder above it says only that the folder changed: if the folder itself
        // changed after the marker it is held back, and with it everything below it. Not when only
        // our own clone of a file now at that path sent it.
        let caseSensitive = watch.folder.caseSensitive
        let laterKeys = current.later.keys
        for path in deletions {
            guard let key = try? PathKey.key(for: path, caseSensitive: caseSensitive) else {
                later.append(path)
                continue
            }
            if laterKeys.contains(where: { $0 == key || $0.hasPrefix(key + "/") }) {
                later.append(path)
                noteHeldBack(id, path, .laterEvent)
            }
        }
        return later
    }

    static func isEarlier(_ a: FileTime, than b: FileTime) -> Bool {
        a.seconds < b.seconds || (a.seconds == b.seconds && a.nanoseconds < b.nanoseconds)
    }

    /// Waits until the folder is recorded through event `target`, starting a capture if nothing else
    /// would, until `deadline`.
    private func waitUntilRecorded(_ id: FolderID, through target: UInt64, deadline: ContinuousClock.Instant) async throws -> Bool {
        guard let watch = watches[id] else { return false }
        // The running capture, and the next one if the batch holds anything: it takes the batch as is.
        let take = watch.batch.isEmpty ? (watch.capture == nil ? 0 : watch.takes) : watch.takes + 1
        if watch.recordedThrough >= target && watch.recordedTakes >= take { return true }
        if watch.capture == nil {
            if watch.batch.isEmpty {
                // Everything received is recorded.
                watches[id]?.recordedThrough = watch.receivedThrough
                return watch.receivedThrough >= target
            }
            startCapture(id)
        }
        let remaining = deadline - .now
        guard remaining > .zero else { return false }
        nextFlushToken += 1
        let token = nextFlushToken
        return try await withCheckedThrowingContinuation { continuation in
            let timer = Task { [weak self] in
                do { try await Task.sleep(for: remaining) } catch { return }  // cancelled: resolved
                await self?.finishRecordWait(token, .success(false))
            }
            recordWaiters[token] = RecordWaiter(folder: id, through: target, take: take, continuation: continuation,
                                                timer: timer)
        }
    }

    private func finishRecordWait(_ token: UInt64, _ result: Result<Bool, any Error>) {
        guard let waiter = recordWaiters.removeValue(forKey: token) else { return }
        waiter.timer?.cancel()
        waiter.continuation.resume(with: result)
    }

    /// Resolves the folder's record waiters that are satisfied, or all of them with `result`.
    private func resolveRecordWaiters(_ id: FolderID, all result: Result<Bool, any Error>? = nil) {
        let recorded = watches[id]?.recordedThrough ?? 0, recordedTakes = watches[id]?.recordedTakes ?? 0
        for (token, waiter) in recordWaiters where waiter.folder == id {
            if let result {
                finishRecordWait(token, result)
            } else if waiter.through <= recorded && waiter.take <= recordedTakes {
                finishRecordWait(token, .success(true))
            }
        }
    }

    private func flushTimedOut(_ token: UInt64) {
        guard flushWaiters[token] != nil else { return }
        watcherLog.notice("a flush marker did not arrive in time; recording what has arrived")
        finishFlush(token, eventID: nil)
    }

    /// Plans a restore (see `SnapshotStore.planRestore`), after recording the changes already made:
    /// that can record a snapshot, as the watcher would anyway, but nothing on disk changes and no
    /// restore is recorded. If recording them fails, the plan is still made from the disk.
    public func planRestore(folder id: FolderID, scope: RestoreScope, at point: RestorePoint,
                            tier: LicenseTier) async throws -> RestorePlan {
        let turn = watches[id] != nil ? await takeTurn(id, until: nil) : false
        defer { if turn { endTurn(id) } }
        await flushBeforeRestore(id)
        return try await store.planRestore(folder: id, scope: scope, at: point, tier: tier)
    }

    /// Runs a confirmed restore (see `SnapshotStore.restore`), after recording the changes already
    /// made, so they get their own snapshot before the "before restore" one.
    public func restore(_ plan: RestorePlan, confirmation: RestoreConfirmation, tier: LicenseTier) async throws
        -> RestoreReport
    {
        let id = plan.folderID
        // A checkpoint asked for during the restore waits for it (or is recorded before it records).
        let turn = watches[id] != nil ? await takeTurn(id, until: nil) : false
        defer { if turn { endTurn(id) } }
        await flushBeforeRestore(id)
        return try await store.restore(plan, confirmation: confirmation, tier: tier)
    }

    /// Replaces the folder's ignore rules (`SnapshotStore.setIgnoreRules`). Paths they newly include
    /// are copied then: never between a checkpoint's start and its recording.
    public func setIgnoreRules(_ text: String, folder id: FolderID) async throws -> CaptureResult? {
        let turn = watches[id] != nil ? await takeTurn(id, until: nil) : false
        defer { if turn { endTurn(id) } }
        return try await store.setIgnoreRules(text, folder: id)
    }

    private func flushBeforeRestore(_ id: FolderID) async {
        guard watches[id] != nil else { return }
        do {
            _ = try await flushNow(id, markerWait: nil, deadline: nil)
        } catch {
            watcherRestoreLog.error("recording changes before a restore failed: \(String(describing: error), privacy: .private)")
        }
    }

    /// Ends a flush's wait: its marker arrived (`complete`), or it timed out, could not be made, or
    /// the stream stopped.
    private func finishFlush(_ token: UInt64, eventID: UInt64?) {
        guard let waiter = flushWaiters.removeValue(forKey: token) else { return }
        waiter.timer?.cancel()
        waiter.continuation.resume(returning: eventID)
    }

    public func status(of folder: FolderID) -> Status? {
        watches[folder]?.status
    }

    private func startWatching(_ folder: Folder, isNew: Bool, warm: Bool = true) async throws {
        let rules = try IgnoreRules(folder.ignoreRules, caseSensitive: folder.caseSensitive)
        var watch = FolderWatch(folder: folder, batch: WatchBatch(folderPath: folder.path, rules: rules, timing: timing),
                                status: Status(state: .watching))
        if folder.paused {
            watch.status.state = .paused
            watches[folder.id] = watch
            return
        }
        if !isNew, try await !journal.hasSnapshots(folder: folder.id) { watch.needsBaseline = true }
        watches[folder.id] = watch
        switch try await rootState(of: folder) {
        case .present: break
        case .missing:
            await markMissing(folder.id)
            return
        case .replaced:
            await markReplaced(folder.id)
            return
        }
        if try await !FolderAccess.canRead(folder.path) {
            await markAccessDenied(folder.id)
            return
        }
        try await subscribe(folder.id, isNew: isNew)
        if warm { await warmUp(folder.id) }
    }

    /// The first marker on a new FSEvents stream takes about ten times longer than later ones
    /// (measured: about 0.2 s, then about 20 ms), longer than a hook checkpoint waits for its marker
    /// (150 ms): the first hook checkpoint after a login, restart or update would be approximate.
    /// So one marker is sent as soon as a stream starts and waited for, at most `flushWait`, before
    /// the folder reports watching. It takes the folder's turn: a checkpoint asked for meanwhile
    /// waits for it (within its own deadline), then finds the stream warm.
    private func warmUp(_ id: FolderID) async {
        guard watches[id]?.subscription != nil else { return }
        let deadline = ContinuousClock.now + timing.flushWait
        let turn = await takeTurn(id, until: deadline)
        defer {
            if turn { endTurn(id) }
            watches[id]?.status.warmingUp = false
        }
        guard turn, let subscription = watches[id]?.subscription else { return }
        nextFlushToken += 1
        let marker = await sendMarker(id, token: nextFlushToken, subscription: subscription, wait: deadline - .now)
        if marker == nil { watcherLog.error("a folder's event stream did not deliver its warm-up marker in time") }
    }

    /// Starts the folder's event stream: from its saved event ID if that can be trusted, otherwise
    /// from now, with a full rescan queued (which sees everything that changed before).
    private func subscribe(_ id: FolderID, isNew: Bool) async throws {
        guard let folder = watches[id]?.folder else { return }
        let current = source.currentEventID()
        let uuid = source.deviceUUID(of: folder.path)
        let resumeFrom: UInt64?
        var rescanReason: String?
        if let saved = folder.lastEventID, let uuid, uuid == folder.deviceUUID, saved <= current {
            resumeFrom = saved
        } else {
            resumeFrom = nil
            if uuid == nil {
                rescanReason = "FSEvents keeps no history for this volume"
            } else if folder.lastEventID == nil {
                rescanReason = "no saved event ID"
            } else if uuid != folder.deviceUUID {
                rescanReason = "the volume's FSEvents history changed"
            } else {
                rescanReason = "the saved event ID is newer than FSEvents' current one"
            }
        }
        // A new folder's baseline was just taken from `folder.lastEventID`: events since then are
        // changes made during the baseline (live changes, not history), and replaying them is
        // enough when the volume keeps history.
        //
        // The volume UUID is saved, in the history and in `watches`, before the stream starts: once
        // it runs, a batch can be recorded during any later `await` of this actor, and it saves the
        // event state with the UUID it finds in `watches`.
        if isNew, uuid != nil, let saved = folder.lastEventID, uuid == folder.deviceUUID || folder.deviceUUID == nil {
            if uuid != folder.deviceUUID {
                try await journal.setEventState(folder: id, lastEventID: saved, deviceUUID: uuid)
                watches[id]?.folder.deviceUUID = uuid
            }
            try await subscribeStream(id, since: saved, replaying: false)
            return
        }
        if let resumeFrom {
            watches[id]?.status.resumes += 1
            try await subscribeStream(id, since: resumeFrom, replaying: true)
        } else {
            watches[id]?.folder.deviceUUID = uuid  // saved with the rescan's snapshot
            try await subscribeStream(id, since: current, replaying: false)
            watches[id]?.batch.requestFullRescan(rescanReason ?? "watching started", at: .now)
            scheduleFlush(id)
        }
    }

    /// Every caller warms the new stream up afterwards (`warmUp`), which ends `warmingUp`.
    private func subscribeStream(_ id: FolderID, since: UInt64, replaying: Bool) async throws {
        guard let uuid = watches[id]?.folder.uuid else { return }
        let markers = try await prepareMarkers(uuid)
        guard var watch = watches[id] else { return }
        let subscription = try source.subscribe(to: watch.folder.path, since: since, markers: markers)
        watch.batch = WatchBatch(folderPath: watch.folder.path, rules: watch.batch.rules, timing: timing,
                                 replaying: replaying)
        watch.subscription = subscription
        watch.status.warmingUp = true
        watch.pump = Task { [weak self] in
            for await delivery in subscription.deliveries {
                guard let self else { return }
                await self.received(delivery, folder: id)
            }
            await self?.streamEnded(id)
        }
        watches[id] = watch
    }

    private func stopWatching(_ id: FolderID) {
        guard let watch = watches[id] else { return }
        for (token, waiter) in flushWaiters where waiter.folder == id { finishFlush(token, eventID: nil) }
        resolveRecordWaiters(id, all: .success(false))
        watch.subscription?.cancel()
        watch.pump?.cancel()
        watch.timer?.cancel()
        watch.recheck?.cancel()
    }

    // MARK: Events

    private func received(_ delivery: FileEventDelivery, folder id: FolderID) {
        switch delivery {
        case .events(let events):
            if watches[id]?.checkpoint != nil { return withhold(events, folder: id) }
            add(events, to: id)
        case .flushed(let token, let eventID):
            if let pending = watches[id]?.checkpoint {
                // Events after the checkpoint's marker are held aside: they are not received yet.
                if pending.token == token {
                    checkpointMarkerArrived(id, eventID)
                } else {
                    watches[id]?.checkpoint?.lastMarker = max(pending.lastMarker, eventID)
                }
            } else if let watch = watches[id] {
                let received = max(watch.receivedThrough, eventID)
                watches[id]?.receivedThrough = received
                // Nothing waiting to be recorded: the folder is recorded through the marker.
                if watch.batch.isEmpty && watch.capture == nil { watches[id]?.recordedThrough = received }
            }
            finishFlush(token, eventID: eventID)
        }
    }

    /// A stream that ends while the folder is still watched failed; it is started again with a full
    /// rescan, after a pause.
    private func streamEnded(_ id: FolderID) {
        guard let watch = watches[id], watch.subscription != nil, watch.status.state == .watching else { return }
        watches[id]?.subscription = nil
        watches[id]?.status.state = .failing("the event stream stopped")
        watches[id]?.timer = Task { [weak self, timing] in
            let delays = timing.retryDelays.isEmpty ? [Duration.seconds(300)] : timing.retryDelays
            for attempt in 0... {
                do { try await Task.sleep(for: delays[min(attempt, delays.count - 1)]) } catch { return }  // cancelled
                guard let self else { return }
                do {
                    try await self.restartStream(id)
                    return
                } catch {
                    watcherLog.error("the event stream could not be restarted: \(String(describing: error), privacy: .public)")
                    await self.markStreamFailing(id, error)
                }
            }
        }
    }

    private func markStreamFailing(_ id: FolderID, _ error: any Error) {
        watches[id]?.status.state = .failing("the event stream could not be restarted: \(error)")
    }

    private func restartStream(_ id: FolderID) async throws {
        guard watches[id] != nil else { return }
        let current = source.currentEventID()
        try await subscribeStream(id, since: current, replaying: false)
        watches[id]?.status.state = .watching
        watches[id]?.batch.requestFullRescan("the event stream was restarted", at: .now)
        scheduleFlush(id)
        await warmUp(id)
    }

    private func scheduleFlush(_ id: FolderID) {
        guard let watch = watches[id], watch.capture == nil else { return }
        watch.timer?.cancel()
        guard let deadline = watch.batch.deadline() else { return }
        watches[id]?.timer = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            await self?.flushIfDue(id)
        }
    }

    private func flushIfDue(_ id: FolderID) {
        guard let watch = watches[id], watch.capture == nil, let deadline = watch.batch.deadline() else { return }
        if deadline > .now { return scheduleFlush(id) }
        startCapture(id)
    }

    // MARK: Recording

    private func add(_ events: [FileEvent], to id: FolderID) {
        if let newest = events.map(\.id).max(), newest > (watches[id]?.receivedThrough ?? 0) {
            watches[id]?.receivedThrough = newest
        }
        watches[id]?.batch.add(events, at: .now)
        scheduleFlush(id)
    }

    @discardableResult
    private func startCapture(_ id: FolderID) -> Task<Void, Never>? {
        guard var watch = watches[id], watch.capture == nil else { return watches[id]?.capture }
        watch.timer?.cancel()
        let flush = watch.batch.take()
        watch.captureThrough = watch.receivedThrough
        watch.takes += 1
        watch.runningFlush = flush
        // Every capture is reviewed: one that started before a checkpoint may end after it.
        let review = CaptureReview(held: Array((watch.checkpoint?.heldBack ?? [:]).values)) { [weak self] entries in
            await self?.review(id, entries: entries) ?? []
        }
        let task = Task { await self.record(flush, folder: id, review: review) }
        watch.capture = task
        watches[id] = watch
        return task
    }

    private func record(_ flush: WatchFlush, folder id: FolderID, review: CaptureReview) async {
        let recorded: Bool
        do {
            recorded = try await perform(flush, folder: id, review: review)
            watches[id]?.failures = 0
            if case .failing = watches[id]?.status.state { watches[id]?.status.state = .watching }
            if watches[id]?.captureAlertPending == true {
                watches[id]?.captureAlertPending = false
                Task { await self.raiseCaptureFailed(id) }
            }
        } catch let heldBack as CaptureHeldBack {
            // It read changes made after a pending checkpoint's marker: made again without them.
            watches[id]?.batch.restore(flush, at: .now)
            watches[id]?.capture = nil
            watches[id]?.runningFlush = nil
            if var pending = watches[id]?.checkpoint, let watch = watches[id] {
                for path in heldBack.paths where !path.isEmpty {
                    if let key = try? PathKey.key(for: path, caseSensitive: watch.folder.caseSensitive) {
                        pending.heldBack[key] = path
                    }
                }
                watches[id]?.checkpoint = pending
                if recordWaiters.values.contains(where: { $0.folder == id }) {
                    startCapture(id)
                    return
                }
            }
            scheduleFlush(id)
            return
        } catch SnapshotStore.Problem.folderMissing, SnapshotStore.Problem.folderNotOnStoreVolume {
            watches[id]?.batch.restore(flush, at: .now)
            watches[id]?.capture = nil
            watches[id]?.runningFlush = nil
            resolveRecordWaiters(id, all: .success(false))
            await markMissing(id)
            return
        } catch {
            watcherLog.error("recording changes failed: \(String(describing: error), privacy: .private)")
            await reportFailure(error)
            guard watches[id] != nil else { return }
            if case StoreFiles.Problem.system(_, _, let code) = error, code == EPERM || code == EACCES,
               let path = watches[id]?.folder.path, (try? await FolderAccess.canRead(path)) == false {
                watches[id]?.batch.restore(flush, at: .now)
                watches[id]?.capture = nil
                watches[id]?.runningFlush = nil
                resolveRecordWaiters(id, all: .success(false))
                await markAccessDenied(id)
                return
            }
            let diskFull = DiskFull.matches(error)
            if diskFull { await raiseCaptureFailed(id) }
            guard watches[id] != nil else { return }
            watches[id]?.batch.restore(flush, at: .now)
            watches[id]?.status.state = .failing(diskFull ? "the disk is full: \(error)" : String(describing: error))
            resolveRecordWaiters(id, all: .failure(WatchFailure(reason: String(describing: error))))
            let failures = (watches[id]?.failures ?? 0) + 1
            watches[id]?.failures = failures
            watches[id]?.capture = nil
            watches[id]?.runningFlush = nil
            let delay = timing.retryDelays.isEmpty ? .seconds(300) : timing.retryDelays[min(failures, timing.retryDelays.count) - 1]
            watches[id]?.timer = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                await self?.startCapture(id)
            }
            return
        }
        guard recorded else {
            // The folder is gone or was replaced: flushes waiting for it are not complete.
            watches[id]?.capture = nil
            watches[id]?.runningFlush = nil
            resolveRecordWaiters(id, all: .success(false))
            scheduleFlush(id)
            return
        }
        if let watch = watches[id] {
            var through = max(watch.recordedThrough, watch.captureThrough)
            // Nothing arrived while it ran (markers do not fill the batch): recorded through them too.
            if watch.batch.isEmpty { through = max(through, watch.receivedThrough) }
            watches[id]?.recordedThrough = through
            watches[id]?.recordedTakes = watch.takes
        }
        watches[id]?.capture = nil
        watches[id]?.runningFlush = nil
        resolveRecordWaiters(id)
        // A flush still waits for changes in the batch: record them now, not after the quiet time.
        if recordWaiters.values.contains(where: { $0.folder == id }), watches[id]?.batch.isEmpty == false {
            startCapture(id)
        } else {
            scheduleFlush(id)
        }
    }

    /// Records `flush`; returns false if nothing was recorded because the folder itself is gone or
    /// was replaced.
    private func perform(_ flush: WatchFlush, folder id: FolderID, review: CaptureReview) async throws -> Bool {
        // With paths held back, the saved event ID would pass over their changes: kept as it was, so
        // a restart before they are recorded finds them again.
        let eventID = review.held.isEmpty ? flush.eventID : nil
        guard let folder = watches[id]?.folder else { return false }
        if flush.rootChanged {
            switch try await rootState(of: folder) {
            case .present: break
            case .missing:
                watches[id]?.batch.restore(WatchFlush(fullRescan: flush.fullRescan, eventID: flush.eventID), at: .now)
                await markMissing(id)
                return false
            case .replaced:
                await markReplaced(id)
                return false
            }
        }
        if let reason = flush.fullRescan {
            watcherLog.notice("rescanning a watched folder: \(reason, privacy: .public)")
            let uuid = source.deviceUUID(of: folder.path)
            let baseline = watches[id]?.needsBaseline == true
            _ = try await store.rescan(folder: id, eventID: eventID, deviceUUID: uuid,
                                       trigger: baseline ? .baseline : .rescan, review: review)
            watches[id]?.needsBaseline = false
            watches[id]?.folder.deviceUUID = uuid
            watches[id]?.status.fullRescans += 1
        } else if !flush.paths.isEmpty {
            hooks.beforeCapture?(flush.paths)
            _ = try await store.capture(folder: id, paths: flush.paths, trigger: flush.replayed ? .rescan : .change,
                                        eventID: eventID, review: review)
            watches[id]?.status.captures += 1
        } else if let eventID {
            try await journal.setEventState(folder: id, lastEventID: eventID, deviceUUID: folder.deviceUUID)
        }
        if let eventID { watches[id]?.folder.lastEventID = eventID }
        return true
    }

    // MARK: The folder itself

    private enum RootState {
        case present, missing, replaced
    }

    /// Whether the watched folder is still at its path: the same directory (device and inode) as
    /// when it was added. A folder recorded before inodes were kept adopts the current one.
    private func rootState(of folder: Folder) async throws -> RootState {
        let storeRoot = store.locations.storeRoot.path
        let path = folder.path
        let found = try await StoreFiles.perform { () throws -> (FileIdentity, Bool, dev_t)? in
            var info = stat()
            guard lstat(path, &info) == 0 else {
                if errno == ENOENT || errno == ENOTDIR { return nil }
                throw StoreFiles.Problem.system("lstat", path: path, errno: errno)
            }
            var store = stat()
            guard stat(storeRoot, &store) == 0 else { throw StoreFiles.Problem.system("stat", path: storeRoot, errno: errno) }
            return (FileIdentity(info), info.st_mode & S_IFMT == S_IFDIR, store.st_dev)
        }
        guard let (identity, isDirectory, storeDevice) = found else { return .missing }
        guard isDirectory, identity.device == storeDevice else { return .replaced }
        guard let expected = folder.rootInode else {
            try await journal.setRootInode(folder: folder.id, identity.inode)
            watches[folder.id]?.folder.rootInode = identity.inode
            return .present
        }
        return identity.inode == expected ? .present : .replaced
    }

    /// A capture of the folder failed because the disk is full (`DiskFull`). The history may be
    /// unable to take the alert now: then it waits for the folder's next successful capture.
    private func raiseCaptureFailed(_ id: FolderID) async {
        guard let folder = watches[id]?.folder else { return }
        do {
            try await journal.raiseAlert(.captureFailed, details: ["folder": folder.path, "reason": "disk_full"])
        } catch {
            watcherLog.error("could not raise the capture-failed alert: \(String(describing: error), privacy: .public)")
            watches[id]?.captureAlertPending = true
        }
    }

    private func markMissing(_ id: FolderID) async {
        guard let folder = watches[id]?.folder else { return }
        if watches[id]?.status.state != .missing {
            watcherLog.error("a watched folder is missing: \(folder.path, privacy: .private)")
            do { try await journal.raiseAlert(.folderMissing, details: ["folder": folder.path]) } catch {
                watcherLog.error("could not raise the missing-folder alert: \(String(describing: error), privacy: .public)")
            }
        }
        stopStream(id)
        watches[id]?.status.state = .missing
        scheduleRecheck(id)
    }

    private func markReplaced(_ id: FolderID) async {
        guard let folder = watches[id]?.folder else { return }
        if watches[id]?.status.state != .replaced {
            watcherLog.error("another folder is at a watched folder's path: \(folder.path, privacy: .private)")
            do { try await journal.raiseAlert(.folderReplaced, details: ["folder": folder.path]) } catch {
                watcherLog.error("could not raise the replaced-folder alert: \(String(describing: error), privacy: .public)")
            }
        }
        stopStream(id)
        watches[id]?.status.state = .replaced
        scheduleRecheck(id)
    }

    private func markAccessDenied(_ id: FolderID) async {
        guard let folder = watches[id]?.folder else { return }
        if watches[id]?.status.state != .accessDenied {
            watcherLog.error("macOS does not let AgentUndo read a watched folder: \(folder.path, privacy: .private)")
            do { try await journal.raiseAlert(.folderAccessDenied, details: ["folder": folder.path]) } catch {
                watcherLog.error("could not raise the access alert: \(String(describing: error), privacy: .public)")
            }
        }
        stopStream(id)
        watches[id]?.status.state = .accessDenied
        scheduleRecheck(id)
    }

    private func stopStream(_ id: FolderID) {
        for (token, waiter) in flushWaiters where waiter.folder == id { finishFlush(token, eventID: nil) }
        resolveRecordWaiters(id, all: .success(false))
        watches[id]?.subscription?.cancel()
        watches[id]?.subscription = nil
        watches[id]?.pump?.cancel()
        watches[id]?.pump = nil
        watches[id]?.timer?.cancel()
    }

    /// Looks for a missing or replaced folder again every `missingRecheck`; when the folder itself is
    /// back, watching restarts with a full rescan.
    private func scheduleRecheck(_ id: FolderID) {
        watches[id]?.recheck?.cancel()
        watches[id]?.recheck = Task { [weak self, timing] in
            while !Task.isCancelled {
                try? await Task.sleep(for: timing.missingRecheck)
                guard !Task.isCancelled, let self else { return }
                if await self.recheckRoot(id) { return }
            }
        }
    }

    /// Returns true when the folder is back and watched again.
    private func recheckRoot(_ id: FolderID) async -> Bool {
        guard let folder = watches[id]?.folder else { return true }
        do {
            // Missing or replaced: still not ours; checked again later. Still unreadable: the same.
            guard try await rootState(of: folder) == .present else { return false }
            guard try await FolderAccess.canRead(folder.path) else { return false }
        } catch {
            // Unknown is not "present": keep waiting and check again.
            watcherLog.error("could not check a watched folder: \(String(describing: error), privacy: .public)")
            return false
        }
        watches[id]?.status.state = .watching
        watches[id]?.recheck = nil
        do {
            try await subscribeStream(id, since: source.currentEventID(), replaying: false)
            watches[id]?.batch.requestFullRescan("the folder is back", at: .now)
            scheduleFlush(id)
        } catch {
            watches[id]?.status.state = .failing(String(describing: error))
            return false
        }
        await warmUp(id)
        return true
    }
}

extension Watcher {
    /// Makes the folder's marker directory (`EngineLocations.markersDirectory`), empties it of
    /// markers left by an earlier run, and returns its path as FSEvents reports it.
    fileprivate func prepareMarkers(_ folderUUID: String) async throws -> String {
        let parent = store.locations.markersDirectory.path
        return try await onFlushQueue { try MarkerDirectory.prepareBlocking(parent: parent, name: folderUUID) }
    }

    fileprivate func removeMarkers(of folder: Folder) async {
        let directory = store.locations.markersDirectory.appendingPathComponent(folder.uuid).path
        do { try await onFlushQueue { try MarkerDirectory.removeBlocking(directory) } } catch {
            watcherLog.error("a marker directory could not be removed: \(String(describing: error), privacy: .public)")
        }
    }

    private func onFlushQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            eventFlushQueue.async { continuation.resume(with: Result { try work() }) }
        }
    }
}

/// Marker directories: one per folder, holding only `flush-<uuid>` files while flushes wait.
enum MarkerDirectory {
    static let prefix = "flush-"

    static func prepareBlocking(parent: String, name: String) throws -> String {
        let directory = parent + "/" + name
        for path in [parent, directory] {
            if mkdir(path, 0o700) != 0 && errno != EEXIST { throw StoreFiles.Problem.system("mkdir", path: path, errno: errno) }
            var info = stat()
            guard lstat(path, &info) == 0 else { throw StoreFiles.Problem.system("lstat", path: path, errno: errno) }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw StoreFiles.Problem.notADirectory(path) }
        }
        try removeMarkersBlocking(in: directory)
        guard let resolved = realpath(directory, nil) else { throw StoreFiles.Problem.system("realpath", path: directory, errno: errno) }
        defer { free(resolved) }
        return String(validatingCString: resolved) ?? directory
    }

    static func removeBlocking(_ directory: String) throws {
        do { try removeMarkersBlocking(in: directory) } catch StoreFiles.Problem.system(_, _, ENOENT) { return }
        if rmdir(directory) != 0 && errno != ENOENT { throw StoreFiles.Problem.system("rmdir", path: directory, errno: errno) }
    }

    /// Removes the markers in `directory`; anything else there is left alone.
    private static func removeMarkersBlocking(in directory: String) throws {
        let descriptor = open(directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw StoreFiles.Problem.system("open", path: directory, errno: errno) }
        guard let stream = fdopendir(descriptor) else {
            let code = errno
            close(descriptor)
            throw StoreFiles.Problem.system("fdopendir", path: directory, errno: code)
        }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(decoding: raw.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name.hasPrefix(prefix) { names.append(name) }
        }
        for name in names where unlinkat(dirfd(stream), name, 0) != 0 && errno != ENOENT {
            throw StoreFiles.Problem.system("unlink", path: directory + "/" + name, errno: errno)
        }
    }
}

/// Where flushes make their markers and marker directories are prepared: file system calls, kept
/// off the concurrency pool and off the store's queue (a long baseline must not hold a checkpoint).
private let eventFlushQueue = DispatchQueue(label: "io.github.decodingafterlife.undokit.fsevents-flush")

public struct WatchFailure: Error, CustomStringConvertible {
    public var reason: String
    public var description: String { "recording changes failed: \(reason)" }
}
