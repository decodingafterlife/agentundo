import Darwin
import Foundation
import os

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
///   rename in the same capture. `flush(folder:)` records at once (checkpoints use it), after
///   waiting, for at most `WatchTiming.flushWait`, for every change made before it to arrive.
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
    }

    public let store: SnapshotStore
    private let source: any FileEventSource
    private let timing: WatchTiming
    private let hooks: WatcherTestHooks
    private var watches: [FolderID: FolderWatch] = [:]
    private var failureHandler: (@Sendable (any Error) async -> Void)?
    private var nextFlushToken: UInt64 = 0
    private var flushWaiters: [UInt64: FlushWaiter] = [:]

    private struct FlushWaiter {
        var folder: FolderID
        var continuation: CheckedContinuation<Bool, Never>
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
        var failures = 0
        /// Nothing was recorded for the folder yet (its baseline was interrupted): the first full
        /// rescan records a baseline.
        var needsBaseline = false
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
        for folder in try await journal.folders() where watches[folder.id] == nil {
            do {
                try await startWatching(folder, isNew: false)
            } catch {
                watcherLog.error("a watched folder could not be started: \(String(describing: error), privacy: .public)")
                await reportFailure(error)
                markStartFailed(folder, error)
            }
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
        let (folder, baseline) = try await store.watch(path, eventID: eventID, progress: progress)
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
                        do { try await self.flush(folder: id) } catch {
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
            do { try await flush(folder: id) } catch {
                watcherLog.error("pending changes not recorded at unwatch: \(String(describing: error), privacy: .public)")
            }
            stopWatching(id)
            if let folder = watches[id]?.folder { await removeMarkers(of: folder) }
            watches[id] = nil
        }
        return try await store.unwatch(folder: id)
    }

    /// Records the folder's changes now. First every event of a change made before the call is
    /// collected (checkpoints call this before recording, so they include the changes just made):
    /// a marker goes through the folder's event stream and the flush waits for it, for at most
    /// `wait` (`WatchTiming.flushWait` if nil). Returns whether the marker arrived; if not (timed
    /// out, the folder not streaming, the marker not made), what has arrived is recorded anyway and
    /// the last changes may come in a later snapshot.
    @discardableResult
    public func flush(folder id: FolderID, wait: Duration? = nil) async throws -> Bool {
        guard let watch = watches[id] else { throw SnapshotStore.Problem.unknownFolder(id) }
        var complete = false
        if let subscription = watch.subscription {
            nextFlushToken += 1
            let token = nextFlushToken
            let limit = wait ?? timing.flushWait
            complete = await withCheckedContinuation { continuation in
                let timer = Task { [weak self] in
                    do { try await Task.sleep(for: limit) } catch { return }  // cancelled: the marker came
                    await self?.flushTimedOut(token)
                }
                flushWaiters[token] = FlushWaiter(folder: id, continuation: continuation, timer: timer)
                eventFlushQueue.async {
                    if !subscription.flushBlocking(token: token) {
                        Task { await self.finishFlush(token, complete: false) }
                    }
                }
            }
        }
        await watches[id]?.capture?.value
        guard watches[id] != nil else { return complete }
        if watches[id]?.batch.isEmpty == false { await startCapture(id)?.value }
        if case .failing(let reason) = watches[id]?.status.state { throw WatchFailure(reason: reason) }
        return complete
    }

    private func flushTimedOut(_ token: UInt64) {
        guard flushWaiters[token] != nil else { return }
        watcherLog.notice("a flush marker did not arrive in time; recording what has arrived")
        finishFlush(token, complete: false)
    }

    /// Plans a restore (see `SnapshotStore.planRestore`), after recording the changes already made:
    /// that can record a snapshot, as the watcher would anyway, but nothing on disk changes and no
    /// restore is recorded. If recording them fails, the plan is still made from the disk.
    public func planRestore(folder id: FolderID, scope: RestoreScope, at point: RestorePoint,
                            tier: LicenseTier) async throws -> RestorePlan {
        await flushBeforeRestore(id)
        return try await store.planRestore(folder: id, scope: scope, at: point, tier: tier)
    }

    /// Runs a confirmed restore (see `SnapshotStore.restore`), after recording the changes already
    /// made, so they get their own snapshot before the "before restore" one.
    public func restore(_ plan: RestorePlan, confirmation: RestoreConfirmation, tier: LicenseTier) async throws
        -> RestoreReport
    {
        await flushBeforeRestore(plan.folderID)
        return try await store.restore(plan, confirmation: confirmation, tier: tier)
    }

    private func flushBeforeRestore(_ id: FolderID) async {
        do {
            try await flush(folder: id)
        } catch {
            watcherRestoreLog.error("recording changes before a restore failed: \(String(describing: error), privacy: .private)")
        }
    }

    /// Ends a flush's wait: its marker arrived (`complete`), or it timed out, could not be made, or
    /// the stream stopped.
    private func finishFlush(_ token: UInt64, complete: Bool) {
        guard let waiter = flushWaiters.removeValue(forKey: token) else { return }
        waiter.timer?.cancel()
        waiter.continuation.resume(returning: complete)
    }

    public func status(of folder: FolderID) -> Status? {
        watches[folder]?.status
    }

    private func startWatching(_ folder: Folder, isNew: Bool) async throws {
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

    private func subscribeStream(_ id: FolderID, since: UInt64, replaying: Bool) async throws {
        guard let uuid = watches[id]?.folder.uuid else { return }
        let markers = try await prepareMarkers(uuid)
        guard var watch = watches[id] else { return }
        let subscription = try source.subscribe(to: watch.folder.path, since: since, markers: markers)
        watch.batch = WatchBatch(folderPath: watch.folder.path, rules: watch.batch.rules, timing: timing,
                                 replaying: replaying)
        watch.subscription = subscription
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
        for (token, waiter) in flushWaiters where waiter.folder == id { finishFlush(token, complete: false) }
        watch.subscription?.cancel()
        watch.pump?.cancel()
        watch.timer?.cancel()
        watch.recheck?.cancel()
    }

    // MARK: Events

    private func received(_ delivery: FileEventDelivery, folder id: FolderID) {
        switch delivery {
        case .events(let events):
            watches[id]?.batch.add(events, at: .now)
            scheduleFlush(id)
        case .flushed(let token):
            finishFlush(token, complete: true)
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

    @discardableResult
    private func startCapture(_ id: FolderID) -> Task<Void, Never>? {
        guard var watch = watches[id], watch.capture == nil else { return watches[id]?.capture }
        watch.timer?.cancel()
        let flush = watch.batch.take()
        let task = Task { await self.record(flush, folder: id) }
        watch.capture = task
        watches[id] = watch
        return task
    }

    private func record(_ flush: WatchFlush, folder id: FolderID) async {
        do {
            try await perform(flush, folder: id)
            watches[id]?.failures = 0
            if case .failing = watches[id]?.status.state { watches[id]?.status.state = .watching }
        } catch SnapshotStore.Problem.folderMissing, SnapshotStore.Problem.folderNotOnStoreVolume {
            watches[id]?.batch.restore(flush, at: .now)
            watches[id]?.capture = nil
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
                await markAccessDenied(id)
                return
            }
            watches[id]?.batch.restore(flush, at: .now)
            watches[id]?.status.state = .failing(String(describing: error))
            let failures = (watches[id]?.failures ?? 0) + 1
            watches[id]?.failures = failures
            watches[id]?.capture = nil
            let delay = timing.retryDelays.isEmpty ? .seconds(300) : timing.retryDelays[min(failures, timing.retryDelays.count) - 1]
            watches[id]?.timer = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                await self?.startCapture(id)
            }
            return
        }
        watches[id]?.capture = nil
        scheduleFlush(id)
    }

    private func perform(_ flush: WatchFlush, folder id: FolderID) async throws {
        guard let folder = watches[id]?.folder else { return }
        if flush.rootChanged {
            switch try await rootState(of: folder) {
            case .present: break
            case .missing:
                watches[id]?.batch.restore(WatchFlush(fullRescan: flush.fullRescan, eventID: flush.eventID), at: .now)
                await markMissing(id)
                return
            case .replaced:
                await markReplaced(id)
                return
            }
        }
        if let reason = flush.fullRescan {
            watcherLog.notice("rescanning a watched folder: \(reason, privacy: .public)")
            let uuid = source.deviceUUID(of: folder.path)
            let baseline = watches[id]?.needsBaseline == true
            _ = try await store.rescan(folder: id, eventID: flush.eventID, deviceUUID: uuid,
                                       trigger: baseline ? .baseline : .rescan)
            watches[id]?.needsBaseline = false
            watches[id]?.folder.deviceUUID = uuid
            watches[id]?.status.fullRescans += 1
        } else if !flush.paths.isEmpty {
            hooks.beforeCapture?(flush.paths)
            _ = try await store.capture(folder: id, paths: flush.paths, trigger: flush.replayed ? .rescan : .change,
                                        eventID: flush.eventID)
            watches[id]?.status.captures += 1
        } else if let eventID = flush.eventID {
            try await journal.setEventState(folder: id, lastEventID: eventID, deviceUUID: folder.deviceUUID)
        }
        if let eventID = flush.eventID { watches[id]?.folder.lastEventID = eventID }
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
        for (token, waiter) in flushWaiters where waiter.folder == id { finishFlush(token, complete: false) }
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
