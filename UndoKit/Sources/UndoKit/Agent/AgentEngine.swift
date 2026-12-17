import Darwin
import Foundation
import os
import UndoIPC

private let engineLog = Logger(subsystem: "io.github.decodingafterlife.undokit", category: "engine")

/// The engine the agent runs: opens the history, watches the folders, runs maintenance, answers the
/// app and the CLI, recovers from a damaged history while running, and stops cleanly.
///
/// Startup, in order: open the history (`HistoryStartup.open`: a damaged database is recovered, and
/// the store is checked against it), finish interrupted restores, finish pending deletions, record
/// the gap since the last run (`Journal.beginRun`, once per process: sleep is not a gap), ingest the
/// missed-checkpoint spool, start watching (each folder on its own), ingest the spool again (the
/// hook may have spooled while the agent started), then heartbeat and maintenance ticks.
///
/// - A database from a newer AgentUndo, or not ours: `degraded`, nothing watched or written, and no
///   retry (only an update fixes it). The agent keeps running so the app can say why.
/// - Another agent holds the data folder's lock (`AgentLock`, taken before the history is opened):
///   `degraded` ("another AgentUndo agent is running"), nothing opened, retried like any other
///   startup error (the other may be an agent that is still stopping).
/// - Any other startup error: `degraded`, retried after 5 s, 30 s, then every 5 minutes.
/// - SQLite reporting corruption while running (or a failed weekly integrity check): watching stops,
///   the history is reopened with a full check and recovered if damaged (`HistoryStartup.Reopen`),
///   and everything starts again.
/// Hooks for tests only.
package struct EngineTestHooks: Sendable {
    /// Runs (on the store's file queue) after the history is closed for a recovery, before it is
    /// reopened: tests damage the database here.
    package var afterTearDown: (@Sendable () -> Void)?

    package init(afterTearDown: (@Sendable () -> Void)? = nil) {
        self.afterTearDown = afterTearDown
    }
}

public actor AgentEngine {
    public enum State: Sendable, Equatable {
        case starting
        case running
        case recovering
        case stopping
        case stopped
        /// Not watching; `reason` says why. `retrying`: started again automatically.
        case degraded(reason: String, retrying: Bool)

        public var name: String {
            switch self {
            case .starting: "starting"
            case .running: "running"
            case .recovering: "recovering"
            case .stopping: "stopping"
            case .stopped: "stopped"
            case .degraded: "degraded"
            }
        }

        public var summary: String {
            if case .degraded(let reason, _) = self { return "degraded: \(reason)" }
            return name
        }
    }

    public struct Configuration: Sendable {
        public var locations: EngineLocations
        public var clock: any WallClock
        public var eventSource: any FileEventSource
        public var watchTiming: WatchTiming
        public var maintenanceTiming: MaintenanceScheduler.Timing
        public var tickInterval: Duration
        public var heartbeatInterval: Duration
        public var startRetryDelays: [Duration]
        /// A checkpoint from the hook (one with a session) waits at most `hookMarkerWait` for its
        /// flush marker and `hookCheckpointDeadline` in all for the changes made before it to be
        /// recorded (`HookTiming`); past either it is recorded at once as approximate. Other
        /// checkpoints use `WatchTiming.flushWait` and `WatchTiming.flushDeadline`.
        public var hookMarkerWait: Duration
        public var hookCheckpointDeadline: Duration
        /// How long a stop may spend recording pending changes.
        public var stopFlushDeadline: Duration
        /// How long recording pending changes may take before sleep.
        public var sleepFlushDeadline: Duration
        /// A second corruption report within this time replaces the history without a check.
        public var repeatedCorruptionWindow: TimeInterval
        public var license: @Sendable () async -> LicenseStatus
        /// A problem found before the engine was made (the process-wide iCloud policy could not be
        /// set): the engine stays degraded and never watches, since it might download placeholders.
        public var refusal: String?

        public init(locations: EngineLocations, clock: any WallClock = SystemWallClock(),
                    eventSource: any FileEventSource = FSEventsSource(), watchTiming: WatchTiming = .standard,
                    maintenanceTiming: MaintenanceScheduler.Timing = .init(), tickInterval: Duration = .seconds(300),
                    heartbeatInterval: Duration = .seconds(60),
                    startRetryDelays: [Duration] = [.seconds(5), .seconds(30), .seconds(300)],
                    stopFlushDeadline: Duration = .seconds(10), sleepFlushDeadline: Duration = .seconds(5),
                    repeatedCorruptionWindow: TimeInterval = 3600, hookMarkerWait: Duration = HookTiming.markerWait,
                    hookCheckpointDeadline: Duration = HookTiming.checkpointDeadline,
                    license: @escaping @Sendable () async -> LicenseStatus = { .noKey }, refusal: String? = nil) {
            self.locations = locations
            self.clock = clock
            self.eventSource = eventSource
            self.watchTiming = watchTiming
            self.maintenanceTiming = maintenanceTiming
            self.tickInterval = tickInterval
            self.heartbeatInterval = heartbeatInterval
            self.startRetryDelays = startRetryDelays
            self.stopFlushDeadline = stopFlushDeadline
            self.hookMarkerWait = hookMarkerWait
            self.hookCheckpointDeadline = hookCheckpointDeadline
            self.sleepFlushDeadline = sleepFlushDeadline
            self.repeatedCorruptionWindow = repeatedCorruptionWindow
            self.license = license
            self.refusal = refusal
        }
    }

    /// A previewed restore waiting for confirmation, kept for `planLifetime`.
    private struct HeldPlan {
        var plan: RestorePlan
        var at: Date
    }

    public let configuration: Configuration
    public private(set) var state: State = .starting
    private var journal: Journal?
    /// Held from the first start until `stop`: no other engine opens this data folder's history.
    private var lock: AgentLock?
    private var store: SnapshotStore?
    private var watcher: Watcher?
    private var scheduler: MaintenanceScheduler?
    private var background: [Task<Void, Never>] = []
    private var retry: Task<Void, Never>?
    private var lastCorruption: Date?
    private var plans: [String: HeldPlan] = [:]
    /// Watches in progress, by the request ID the client chose.
    private var progress: [String: CopyProgress] = [:]
    private static let planLifetime: TimeInterval = 600

    private let hooks: EngineTestHooks

    public init(configuration: Configuration) {
        self.init(configuration: configuration, hooks: EngineTestHooks())
    }

    package init(configuration: Configuration, hooks: EngineTestHooks) {
        self.configuration = configuration
        self.hooks = hooks
    }

    /// The open history, for tests.
    package var currentJournal: Journal? { journal }

    // MARK: Starting

    /// Starts the engine. Never throws: problems end in `degraded` (and retries where they help).
    public func start() async {
        if let refusal = configuration.refusal {
            engineLog.fault("engine not started: \(refusal, privacy: .public)")
            state = .degraded(reason: refusal, retrying: false)
            return
        }
        await bringUp(reopen: .startup, attempt: 0)
    }

    private func bringUp(reopen: HistoryStartup.Reopen, attempt: Int) async {
        guard state != .stopping, state != .stopped else { return }
        do {
            try await startup(reopen: reopen)
            state = .running
            engineLog.notice("engine running")
        } catch let problem as DataFolder.Problem {
            // Needs the user (a symlink or another user's folder at its path): retrying cannot help.
            await tearDown(flush: false)
            engineLog.fault("data folder unusable: \(problem.description, privacy: .private)")
            state = .degraded(reason: problem.description, retrying: false)
        } catch let problem as AgentLock.Problem {
            engineLog.fault("engine not started: \(problem.description, privacy: .public)")
            state = .degraded(reason: problem.description, retrying: true)
            scheduleRetry(attempt: attempt)
        } catch let problem as Journal.OpenProblem {
            await tearDown(flush: false)
            engineLog.fault("history cannot be used: \(problem.description, privacy: .public)")
            state = .degraded(reason: problem.description, retrying: false)
        } catch {
            await tearDown(flush: false)
            engineLog.error("engine start failed: \(String(describing: error), privacy: .public)")
            state = .degraded(reason: String(describing: error), retrying: true)
            scheduleRetry(attempt: attempt)
        }
    }

    private func scheduleRetry(attempt: Int) {
        let delays = configuration.startRetryDelays.isEmpty ? [Duration.seconds(300)] : configuration.startRetryDelays
        let delay = delays[min(attempt, delays.count - 1)]
        retry?.cancel()
        retry = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.bringUp(reopen: .startup, attempt: attempt + 1)
        }
    }

    private func startup(reopen: HistoryStartup.Reopen) async throws {
        let locations = configuration.locations
        if lock == nil {
            let root = locations.root.path
            lock = try await Journal.onOpenQueue { try AgentLock.acquireBlocking(root: root) }
        }
        let outcome = try await HistoryStartup.open(locations: locations, clock: configuration.clock, reopen: reopen)
        let journal = outcome.journal
        self.journal = journal
        let store = try await SnapshotStore.open(journal: journal, locations: locations)
        self.store = store

        do {
            let finished = try await store.finishInterruptedRestores()
            if !finished.isEmpty { engineLog.notice("finished \(finished.count) interrupted restore(s)") }
        } catch {
            // Its rows stay, so the next start tries again; temporary items are always ignored.
            engineLog.error("interrupted restores not finished: \(String(describing: error), privacy: .public)")
            try rethrowIfCorrupt(error)
        }
        do {
            _ = try await journal.completePendingDeletions(StoreLayout(root: locations.storeRoot))
        } catch {
            engineLog.error("pending deletions not finished: \(String(describing: error), privacy: .public)")
            try rethrowIfCorrupt(error)
        }
        // Required before watching: a restore must never hide a time nothing was recorded.
        if let gap = try await journal.beginRun(afterRecovery: outcome.recovery != nil) {
            engineLog.notice("gap recorded: \(gap.kind.rawValue, privacy: .public)")
        }
        await ingestSpool()

        let watcher = Watcher(store: store, source: configuration.eventSource, timing: configuration.watchTiming)
        await watcher.setFailureHandler { [weak self] error in await self?.report(error) }
        self.watcher = watcher
        try await watcher.start()
        await ingestSpool()

        let scheduler = MaintenanceScheduler(
            work: EngineMaintenance(store: store), clock: configuration.clock,
            stateURL: MaintenanceScheduler.stateURL(in: locations), timing: configuration.maintenanceTiming,
            license: configuration.license, lastActivity: { [journal] in try? await journal.lastSnapshotTime() })
        self.scheduler = scheduler
        let heartbeat = configuration.heartbeatInterval
        let tick = configuration.tickInterval
        background = [
            Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: heartbeat) } catch { return }
                    await self?.beat()
                }
            },
            Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: tick) } catch { return }
                    await self?.runTick()
                }
            },
        ]
    }

    private func rethrowIfCorrupt(_ error: any Error) throws {
        if Journal.isCorruption(error) { throw error }
    }

    private func ingestSpool() async {
        guard let journal else { return }
        do {
            let result = try await journal.ingestMissedCheckpoints(from: configuration.locations.spoolDirectory)
            if result.recorded > 0 || result.malformed > 0 {
                engineLog.notice("missed checkpoints: \(result.recorded) recorded, \(result.malformed) malformed")
            }
        } catch {
            // The claimed file is kept and ingested next time.
            engineLog.error("spool not ingested: \(String(describing: error), privacy: .public)")
            await report(error)
        }
    }

    private func beat() async {
        guard state == .running, let journal else { return }
        do { try await journal.heartbeat() } catch {
            engineLog.error("heartbeat failed: \(String(describing: error), privacy: .public)")
            await report(error)
        }
    }

    /// One maintenance tick (also run by tests): ingests any spooled checkpoints, then the scheduler.
    public func runTick() async {
        guard state == .running, let scheduler else { return }
        await ingestSpool()
        do {
            let tick = try await scheduler.tick()
            if tick.damaged {
                await recover(reason: "integrity check failed: \((tick.integrity ?? []).prefix(3).joined(separator: "; "))")
            }
        } catch {
            engineLog.error("maintenance failed: \(String(describing: error), privacy: .public)")
            await report(error)
        }
    }

    // MARK: Corruption while running

    /// Every error the engine runs into while running passes here; SQLite corruption starts recovery.
    public func report(_ error: any Error) async {
        guard state == .running, Journal.isCorruption(error) else { return }
        await recover(reason: String(describing: error))
    }

    /// Stops watching, closes the history, reopens it with a full check (replacing it if damaged, or
    /// at once if corruption was already reported within the last hour), and starts everything again.
    public func recover(reason: String) async {
        guard state == .running else { return }
        state = .recovering
        engineLog.fault("history corruption reported; recovering: \(reason, privacy: .public)")
        let now = configuration.clock.now()
        let repeated = lastCorruption.map { now.timeIntervalSince($0) < configuration.repeatedCorruptionWindow } ?? false
        lastCorruption = now
        plans = [:]
        await tearDown(flush: false)
        if let hook = hooks.afterTearDown { try? await StoreFiles.perform { hook() } }
        state = .starting
        await bringUp(reopen: .afterCorruption(reason, repeated: repeated), attempt: 0)
    }

    private func tearDown(flush: Bool) async {
        for task in background { task.cancel() }
        background = []
        if let watcher { await watcher.stop(deadline: configuration.stopFlushDeadline, flush: flush) }
        watcher = nil
        scheduler = nil
        store = nil
        if let journal {
            do { try await journal.close() } catch {
                engineLog.error("history not closed cleanly: \(String(describing: error), privacy: .public)")
            }
        }
        journal = nil
    }

    // MARK: Stopping, sleep

    /// A clean stop (SIGTERM at logout, shutdown or unregister): records a heartbeat, records pending
    /// changes for up to `stopFlushDeadline`, marks the stop (the next start records a `stopped`
    /// gap from now), and closes the history.
    public func stop() async {
        retry?.cancel()
        guard state != .stopped, state != .stopping else { return }
        let wasRunning = state == .running
        state = .stopping
        for task in background { task.cancel() }
        background = []
        if wasRunning, let journal {
            // If the stop does not finish, the next start's crash gap begins here.
            try? await journal.heartbeat()
            if let watcher {
                // Each folder's flush waits for its marker, so a change made just before the signal
                // is recorded too (anything later is replayed or rescanned at the next start).
                await watcher.stop(deadline: configuration.stopFlushDeadline)
            }
            watcher = nil
            do { try await journal.endRun() } catch {
                engineLog.error("clean stop not recorded: \(String(describing: error), privacy: .public)")
            }
        }
        await tearDown(flush: false)
        lock = nil
        state = .stopped
        engineLog.notice("engine stopped")
    }

    /// Before sleep: records pending changes (so they are not dated at wake) and a heartbeat (so a
    /// crash during sleep has its gap start here). Sleep itself is not a gap: the process lives on.
    public func willSleep() async {
        guard state == .running, let journal else { return }
        await watcher?.flushAll(deadline: configuration.sleepFlushDeadline)
        do { try await journal.heartbeat() } catch { await report(error) }
    }

    public func didWake(asleepFor seconds: TimeInterval) {
        engineLog.notice("woke after \(Int(seconds)) s; watching continues (no gap)")
    }

    // MARK: Requests from the app and the CLI

    /// Runs one request. Never throws: every failure becomes an `AgentError`.
    public func handle(_ call: AgentCall) async -> Result<AgentResponse, AgentError> {
        switch call {
        case .hello:
            return .success(.hello(AgentHello(agentVersion: UndoKitInfo.version, protocolVersion: AgentProtocol.version,
                                              state: state.summary)))
        case .status:
            return .success(.status(await statusInfo()))
        default:
            break
        }
        guard state == .running, let journal, let store, let watcher else {
            return .failure(.notReady(state: state.summary))
        }
        do {
            return .success(try await run(call, journal: journal, store: store, watcher: watcher))
        } catch let error as AgentError {
            return .failure(error)
        } catch {
            await report(error)
            return .failure(Self.agentError(error))
        }
    }

    private func run(_ call: AgentCall, journal: Journal, store: SnapshotStore, watcher: Watcher) async throws
        -> AgentResponse
    {
        switch call {
        case .hello, .status:
            preconditionFailure("answered above")
        case .alerts:
            return .alerts(try await journal.activeAlerts().map {
                AlertInfo(id: $0.id, kind: $0.kind, createdAt: $0.createdAt, detail: $0.detail)
            })
        case .dismissAlert(let id):
            try await journal.dismissAlert(id)
            return .done
        case .watch(let path, let requestID):
            return try await watch(path, requestID: requestID, journal: journal, watcher: watcher)
        case .progress(let requestID):
            return .progress(progress[requestID].map {
                let state = $0.current
                return ProgressInfo(phase: state.phase.rawValue, files: state.files, bytes: state.bytes,
                                    startedAt: state.startedAt)
            })
        case .unwatch(let path, let keepHistory):
            let (folder, relative) = try await resolve(path, journal: journal)
            guard relative.isEmpty else {
                throw AgentError.refused("\(path) is inside the watched folder \(folder.path); unwatch that folder instead")
            }
            guard keepHistory else {
                throw AgentError.refused("deleting a folder's history needs confirmation in the AgentUndo app")
            }
            return .unwatched(at: try await watcher.unwatch(folder: folder.id))
        case .listFolders:
            let statuses = await watcher.statuses()
            return .folders(try await journal.folders().map { Self.info($0, statuses[$0.id]) })
        case .timeline(let path, let since, let until, let limit):
            let (folder, relative) = try await resolve(path, journal: journal)
            if !relative.isEmpty { return try await run(.pathHistory(path: path, limit: limit), journal: journal,
                                                        store: store, watcher: watcher) }
            return .timeline(try await timeline(folder, since: since, until: until, limit: limit, journal: journal))
        case .pathHistory(let path, let limit):
            let (folder, relative) = try await resolve(path, journal: journal)
            guard !relative.isEmpty else {
                throw AgentError.refused("\(path) is the watched folder itself; use its timeline")
            }
            let versions = try await journal.versions(of: relative, folder: folder.id, limit: max(1, min(limit, 10_000)))
            return .pathHistory(PathHistoryInfo(
                folderPath: folder.path, relativePath: versions.first?.entry.relativePath ?? relative,
                versions: versions.map {
                    PathVersionInfo(snapshotID: $0.entry.snapshotID, time: $0.time, kind: $0.entry.kind.rawValue,
                                    size: $0.entry.size, issue: $0.entry.issue?.rawValue)
                }))
        case .previewRestore(let request):
            return .restorePreview(try await preview(request, journal: journal, watcher: watcher))
        case .confirmRestore(let confirm):
            return .restoreResult(try await confirmRestore(confirm, watcher: watcher))
        case .checkpoint(let path, let label, let sessionID, let agent):
            let (folder, _) = try await resolve(path, journal: journal)
            let fromHook = sessionID != nil
            return .checkpoint(Self.info(try await watcher.checkpoint(
                folder: folder.id, label: label, sessionID: sessionID, agent: agent,
                markerWait: fromHook ? configuration.hookMarkerWait : nil,
                deadline: fromHook ? configuration.hookCheckpointDeadline : nil)))
        case .sessions(let limit):
            return .sessions(try await journal.sessions(limit: min(max(limit, 1), 10_000)).map(Self.info))
        case .hook(let request):
            let checkpoints: [SnapshotInfo]
            do {
                checkpoints = try await hookCheckpoints(request, journal: journal, watcher: watcher)
            } catch {
                await noteHookEvent(request, journal: journal)
                throw error
            }
            await noteHookEvent(request, journal: journal)
            return .hook(checkpoints)
        case .ignoreRules(let id):
            guard let folder = try await journal.folder(id) else { throw AgentError.notFound("folder \(id)") }
            return .ignoreRules(folder.ignoreRules)
        case .setIgnoreRules(let id, let text):
            _ = try await watcher.setIgnoreRules(text, folder: id)
            return .done
        case .doctor:
            return .doctor(await doctor(journal: journal, store: store, watcher: watcher))
        }
    }

    private func preview(_ request: RestoreRequest, journal: Journal, watcher: Watcher) async throws
        -> RestorePreviewInfo
    {
        guard RestoreInitiator(rawValue: request.initiator) != nil else {
            throw AgentError.refused("unknown initiator \(request.initiator)")
        }
        guard !request.paths.isEmpty else { throw AgentError.refused("name at least one path to restore") }
        var folder: Folder?
        var relatives: [String] = []
        var whole = false
        for path in request.paths {
            let (found, relative) = try await resolve(path, journal: journal)
            if let folder, folder.id != found.id {
                throw AgentError.refused("\(path) is in \(found.path), not in \(folder.path): restore one folder at a time")
            }
            folder = found
            if relative.isEmpty { whole = true } else { relatives.append(relative) }
        }
        guard let folder else { throw AgentError.refused("name at least one path to restore") }
        let point: RestorePoint
        switch request.target {
        case .time(let date):
            point = .time(date)
        case .snapshot(let id):
            point = .snapshot(id)
        case .checkpoint(let id):
            guard let snapshot = try await journal.snapshot(id), snapshot.folderID == folder.id else {
                throw AgentError.notFound("checkpoint \(id) in \(folder.path)")
            }
            guard snapshot.trigger == .checkpoint else {
                throw AgentError.refused("snapshot \(id) is not a checkpoint (it is a \(snapshot.trigger.rawValue) snapshot); use snapshot:\(id) to restore it anyway")
            }
            point = .snapshot(id)
        case .beforeRestore(let id):
            guard let snapshot = try await journal.snapshot(id), snapshot.folderID == folder.id else {
                throw AgentError.notFound("before-restore snapshot \(id) in \(folder.path)")
            }
            guard snapshot.trigger == .beforeRestore else {
                throw AgentError.refused("snapshot \(id) is not the snapshot a restore saved first (it is a \(snapshot.trigger.rawValue) snapshot)")
            }
            point = .snapshot(id)
        }
        let scope: RestoreScope = whole ? .folder : .paths(relatives)
        let plan = try await watcher.planRestore(folder: folder.id, scope: scope, at: point,
                                                 tier: await configuration.license().retentionTier)
        let now = configuration.clock.now()
        plans = plans.filter { now.timeIntervalSince($0.value.at) < Self.planLifetime }
        plans[plan.hash] = HeldPlan(plan: plan, at: now)
        return RestorePreviewInfo(
            planHash: plan.hash, folderPath: plan.folderPath, targetTime: plan.targetTime,
            snapshotID: plan.targetSnapshot.id, snapshotTime: plan.targetSnapshot.createdAt,
            actions: plan.actions.map {
                RestoreActionInfo(kind: $0.kind.rawValue, path: $0.path, details: $0.details, locked: $0.locked)
            },
            cannot: plan.cannot.map(\.description), unchanged: plan.unchanged, ignored: plan.ignored,
            deletions: plan.deletions, locked: plan.locked, gapNotice: plan.gapNotice?.message, notes: plan.notes)
    }

    private func confirmRestore(_ confirm: RestoreConfirm, watcher: Watcher) async throws -> RestoreResultInfo {
        let now = configuration.clock.now()
        guard let held = plans[confirm.planHash], now.timeIntervalSince(held.at) < Self.planLifetime else {
            throw AgentError.refused("this preview has expired or is unknown; preview the restore again")
        }
        guard let initiator = RestoreInitiator(rawValue: confirm.initiator) else {
            throw AgentError.refused("unknown initiator \(confirm.initiator)")
        }
        plans[confirm.planHash] = nil
        let report = try await watcher.restore(
            held.plan, confirmation: RestoreConfirmation(planHash: confirm.planHash, allowDeletes: confirm.allowDeletes,
                                                         unlockLocked: confirm.unlockLocked, initiator: initiator),
            tier: await configuration.license().retentionTier)
        return RestoreResultInfo(targetTime: report.targetTime, beforeSnapshotID: report.beforeSnapshot.id,
                                 restored: report.restored,
                                 notRestored: report.notRestored.map { "\($0.path): \($0.reason)" },
                                 gapNotice: report.gapNotice?.message, notes: report.notes)
    }

    /// The watched folder holding `path` and the path relative to it (`FolderResolver`).
    /// The watched folders a hook event applies to, each with the edited file's path inside it:
    /// the folder holding the edited file; else the one holding `cwd`; else every watched folder
    /// inside `cwd` (Claude started above them). None: no checkpoint, answered at once.
    func hookTargets(_ request: HookRequest, folders: [Folder]) async -> [(folder: Folder, relativePath: String?)] {
        func resolve(_ path: String?) async -> (folder: Folder, relativePath: String)? {
            guard let path else { return nil }
            do { return try await FolderResolver.resolve(path, in: folders) } catch {
                engineLog.error("hook path not resolved: \(String(describing: error), privacy: .private)")
                return nil
            }
        }
        if let found = await resolve(request.filePath) { return [(found.folder, found.relativePath)] }
        if let found = await resolve(request.cwd) { return [(found.folder, nil)] }
        guard let cwd = request.cwd, cwd.hasPrefix("/") else { return [] }
        let prefix = cwd.hasSuffix("/") ? cwd : cwd + "/"
        return folders.filter { $0.path.hasPrefix(prefix) }.map { ($0, nil) }
    }

    /// Records a hook's checkpoint in every folder it applies to, at once, each within the hook's
    /// deadline. A folder that fails is logged and left out; if every one fails, the first error is
    /// thrown.
    private func hookCheckpoints(_ request: HookRequest, journal: Journal, watcher: Watcher) async throws
        -> [SnapshotInfo]
    {
        let targets = await hookTargets(request, folders: try await journal.folders())
        let markerWait = configuration.hookMarkerWait, deadline = configuration.hookCheckpointDeadline
        let results = await withTaskGroup(of: Result<Snapshot, any Error>.self) { group in
            for target in targets {
                group.addTask {
                    // Not `Result { try await ... }`: that initializer is newer than Swift 6.2.
                    do {
                        return .success(try await watcher.checkpoint(
                            folder: target.folder.id, label: request.label(relativePath: target.relativePath),
                            sessionID: request.sessionID, agent: "claude-code", promptID: request.promptID,
                            markerWait: markerWait, deadline: deadline))
                    } catch {
                        return .failure(error)
                    }
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        var snapshots: [SnapshotInfo] = []
        var firstError: (any Error)?
        for result in results {
            switch result {
            case .success(let snapshot): snapshots.append(Self.info(snapshot))
            case .failure(let error):
                engineLog.error("hook checkpoint failed: \(String(describing: error), privacy: .private)")
                firstError = firstError ?? error
            }
        }
        if snapshots.isEmpty, let firstError { throw firstError }
        return snapshots.sorted { ($0.folderID ?? 0) < ($1.folderID ?? 0) }
    }

    /// Counts the hook event in its session (after its checkpoints, so changes recorded before them
    /// count as before the event). A failure is reported, never the hook's answer.
    private func noteHookEvent(_ request: HookRequest, journal: Journal) async {
        var transcriptDirectory: String?
        if let path = request.transcriptPath, path.hasPrefix("/"), let slash = path.lastIndex(of: "/") {
            transcriptDirectory = slash == path.startIndex ? "/" : String(path[..<slash])
        }
        let event = SessionEvent(sessionID: request.sessionID, agent: "claude-code", time: configuration.clock.now(),
                                 cwd: request.cwd, transcriptDirectory: transcriptDirectory, promptID: request.promptID,
                                 startSource: request.event == .sessionStart ? request.source : nil,
                                 endsTurn: request.event == .stop)
        do {
            try await journal.noteSessionEvent(event)
        } catch {
            engineLog.error("a hook event could not be counted in its session: \(String(describing: error), privacy: .public)")
            await report(error)
        }
    }

    private func resolve(_ path: String, journal: Journal) async throws -> (Folder, String) {
        do {
            guard let found = try await FolderResolver.resolve(path, in: try await journal.folders()) else {
                throw AgentError.notFound("no watched folder contains \(path)")
            }
            return found
        } catch FolderResolver.Problem.notAbsolute(let path) {
            throw AgentError.refused("\(path) is not an absolute path")
        } catch FolderResolver.Problem.parentComponent(let path) {
            throw AgentError.refused("\(path) contains '..'; give the path without it")
        }
    }

    /// Checks that macOS lets the agent read the folder before the store opens it (the privacy
    /// dialog would otherwise hold the store's queue, and every folder's captures, until answered),
    /// then watches it. A dialog still unanswered after half a second shows as
    /// `waiting_for_permission` in the progress.
    private func watch(_ path: String, requestID: String?, journal: Journal, watcher: Watcher) async throws
        -> AgentResponse
    {
        let tracker = CopyProgress(now: configuration.clock.now())
        if let requestID { progress[requestID] = tracker }
        defer { if let requestID { progress[requestID] = nil } }
        let slow = Task {
            try await Task.sleep(for: .milliseconds(500))
            if tracker.current.phase == .checking { tracker.set(.waitingForPermission) }
        }
        let access: FolderAccess.Answer
        do {
            access = try await FolderAccess.check(path)
            slow.cancel()
        } catch StoreFiles.Problem.system(_, _, let code) where code == ENOENT {
            slow.cancel()
            throw WatchRefusal.notFound(path)
        } catch StoreFiles.Problem.system(_, _, let code) where code == ENOTDIR {
            slow.cancel()
            throw WatchRefusal.notADirectory(path)
        } catch {
            slow.cancel()
            throw error
        }
        tracker.set(.checking)
        switch access {
        case .readable: break
        case .deniedByPrivacy:
            throw AgentError.privacyDenied(path: path, message: FolderAccess.privacyRefusal(path, home: NSHomeDirectory()))
        case .deniedByPermissions:
            throw AgentError.refused("you do not have permission to read \(path), so AgentUndo cannot copy it")
        }
        let folder: Folder, result: CaptureResult
        do {
            (folder, result) = try await watcher.watch(path, progress: tracker)
        } catch let failed as BaselineFailed {
            throw failed  // listed and watched; its first copy is retried
        } catch where DiskFull.matches(error) {
            // Refused before the folder was added (the history or the folder list could not be
            // written): nothing is listed, and the request can simply be made again.
            throw AgentError.failed("\(path) is not watched: the disk is full. Free some space, then watch it again")
        }
        let statuses = await watcher.statuses()
        let done = tracker.current
        return .watched(WatchResultInfo(
            folder: Self.info(folder, statuses[folder.id]), reattached: result.snapshot?.trigger == .rescan,
            files: done.files, bytes: done.bytes,
            seconds: max(0, configuration.clock.now().timeIntervalSince(done.startedAt))))
    }

    private func timeline(_ folder: Folder, since: Date?, until: Date?, limit: Int, journal: Journal) async throws
        -> TimelineInfo
    {
        let snapshots = try await journal.snapshots(folder: folder.id, since: since, until: until,
                                                    limit: max(1, min(limit, 10_000)))
        let labels = Dictionary(grouping: try await journal.checkpointLabels(on: snapshots.map(\.id)), by: \.snapshotID)
        var infos: [SnapshotInfo] = []
        for snapshot in snapshots {
            var info = Self.info(snapshot)
            for label in labels[snapshot.id] ?? [] {
                var notice: String?
                if let gapID = label.gapID, let gap = try await journal.gap(id: gapID) {
                    notice = GapNotice(gap: gap, restoredSnapshot: snapshot).message
                }
                info.missedCheckpoints.append(MissedCheckpointInfo(
                    label: label.label, sessionID: label.sessionID, requestedAt: label.requestedAt,
                    approximate: label.approximate, gapNotice: notice))
            }
            infos.append(info)
        }
        // Gaps overlapping the range shown: from the oldest snapshot listed (or `since`) to `until`.
        // Only those that concern the folder: its own, and the agent's while the folder was watched
        // (after it was added, outside the times it was not watched, which its own gaps show).
        let lower = since ?? (snapshots.count < limit ? nil : snapshots.map(\.createdAt).min())
        let all = try await journal.gaps()
        let unwatched = all.filter { $0.folderID == folder.id && $0.kind == .unwatched }
        let gaps = all.filter { gap in
            let concerns = gap.folderID == folder.id
                || (gap.folderID == nil && gap.endedAt > folder.addedAt
                    && !unwatched.contains { $0.startedAt <= gap.startedAt && gap.endedAt <= $0.endedAt })
            return concerns && (lower.map { gap.endedAt >= $0 } ?? true) && (until.map { gap.startedAt <= $0 } ?? true)
        }
        return TimelineInfo(folderPath: folder.path, snapshots: infos, gaps: gaps.reversed().map {
            GapInfo(kind: $0.kind.rawValue, startedAt: $0.startedAt, endedAt: $0.endedAt)
        })
    }

    private func statusInfo() async -> AgentStatusInfo {
        var folders: [FolderInfo] = []
        var alerts = 0
        var last: Date?
        var free: Int64?
        if state == .running, let journal, let watcher, let store {
            let statuses = await watcher.statuses()
            folders = ((try? await journal.folders()) ?? []).map { Self.info($0, statuses[$0.id]) }
            alerts = ((try? await journal.activeAlerts()) ?? []).count
            last = try? await journal.lastSnapshotTime()
            free = try? await EngineMaintenance(store: store).freeSpace()
        }
        var detail: String?
        if case .degraded(let reason, _) = state { detail = reason }
        let breaker = await Self.readHookBreaker(configuration.locations.spoolDirectory)
        return AgentStatusInfo(state: state.name, detail: detail, agentVersion: UndoKitInfo.version, folders: folders,
                               activeAlerts: alerts, freeBytes: free, lastSnapshotAt: last,
                               hookBreaker: breaker == .closed ? nil : breaker)
    }

    private static let breakerQueue = DispatchQueue(label: "UndoKit.AgentEngine.hookBreaker")

    /// The hook's breaker file, read off the concurrency pool.
    static func readHookBreaker(_ directory: URL) async -> HookBreaker.State {
        await withCheckedContinuation { continuation in
            breakerQueue.async { continuation.resume(returning: HookBreaker(directory: directory).read()) }
        }
    }

    private func doctor(journal: Journal, store: SnapshotStore, watcher: Watcher) async -> [DoctorCheck] {
        var checks = [DoctorCheck(name: "agent", ok: true, detail: "running, version \(UndoKitInfo.version)")]
        checks.append(DoctorCheck(name: "iCloud placeholders", ok: ProcessPolicy.datalessMaterializationIsOff(),
                                  detail: ProcessPolicy.datalessMaterializationIsOff()
                                      ? "never downloaded by the agent" : "the agent may download iCloud placeholders"))
        let statuses = await watcher.statuses()
        let storeRoot = configuration.locations.storeRoot.path
        var storeInfo = stat()
        let storeDevice = stat(storeRoot, &storeInfo) == 0 ? storeInfo.st_dev : nil
        for folder in (try? await journal.folders()) ?? [] {
            let state = Self.stateName(statuses[folder.id])
            var info = stat()
            let sameVolume = lstat(folder.path, &info) == 0 && info.st_dev == storeDevice
            checks.append(DoctorCheck(name: folder.path, ok: state == "watching" && sameVolume,
                                      detail: sameVolume ? state : "\(state); not on the store's volume"))
        }
        if let free = try? await EngineMaintenance(store: store).freeSpace() {
            checks.append(DoctorCheck(name: "free space", ok: free >= configuration.maintenanceTiming.lowSpaceThreshold,
                                      detail: "\(free / 1_000_000) MB free on the store's volume"))
        }
        return checks
    }

    // MARK: Mapping

    static func info(_ folder: Folder, _ status: Watcher.Status?) -> FolderInfo {
        var detail: String?
        if case .failing(let reason) = status?.state { detail = reason }
        return FolderInfo(id: folder.id, path: folder.path, state: stateName(status), detail: detail,
                          addedAt: folder.addedAt)
    }

    static func stateName(_ status: Watcher.Status?) -> String {
        switch status?.state {
        case nil: "starting"
        case .watching: status?.warmingUp == true ? "starting" : "watching"
        case .paused: "paused"
        case .missing: "missing"
        case .replaced: "replaced"
        case .accessDenied: "access_denied"
        case .failing: "failing"
        }
    }

    static func info(_ session: AgentSession) -> SessionInfo {
        SessionInfo(sessionID: session.sessionID, agent: session.agent, firstEventAt: session.firstEventAt,
                    lastEventAt: session.lastEventAt, cwd: session.cwd, hookEvents: session.hookEvents,
                    missedEvents: session.missedEvents, startSource: session.startSource, stoppedAt: session.stoppedAt,
                    checkpoints: session.checkpoints, folderIDs: session.folders, changedPaths: session.changedPaths)
    }

    static func info(_ snapshot: Snapshot) -> SnapshotInfo {
        var info = SnapshotInfo(id: snapshot.id, folderID: snapshot.folderID, createdAt: snapshot.createdAt,
                     trigger: snapshot.trigger.rawValue, label: snapshot.label, sessionID: snapshot.sessionID,
                     approximate: snapshot.approximate,
                     approximatePaths: snapshot.approximatePaths.isEmpty ? nil : snapshot.approximatePaths,
                     approximateReasons: snapshot.approximateReasons.isEmpty ? nil : snapshot.approximateReasons)
        info.approximateReason = snapshot.approximateReason
        return info
    }

    static func agentError(_ error: any Error) -> AgentError {
        switch error {
        case let error as AgentError: error
        case RestoreProblem.planChanged: .planChanged
        case let problem as RestoreProblem: .refused(problem.description)
        case let refusal as WatchRefusal: .refused(refusal.description)
        case SnapshotStore.Problem.unknownFolder(let id): .notFound("folder \(id)")
        case Journal.Problem.unknownFolder(let id): .notFound("folder \(id)")
        default: .failed(String(describing: error))
        }
    }
}
