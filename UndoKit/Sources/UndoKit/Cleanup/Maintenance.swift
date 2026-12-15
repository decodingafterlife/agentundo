import Darwin
import Foundation
import os

private let maintenanceLog = Logger(subsystem: "io.github.decodingafterlife.undokit", category: "maintenance")

/// The work the maintenance scheduler starts. A protocol so the schedule can be tested with a
/// simulated clock and recorded calls; the engine uses `EngineMaintenance`.
public protocol MaintenanceWork: Sendable {
    func cleanup(license: LicenseStatus) async throws -> CleanupReport
    /// When the newest backup was taken, nil if there is none.
    func newestBackup() async throws -> Date?
    func makeBackup() async throws
    /// `PRAGMA integrity_check`: `["ok"]` when sound.
    func integrityCheck() async throws -> [String]
    /// Bytes available on the store's volume.
    func freeSpace() async throws -> Int64
    func raiseDiskLow(freeBytes: Int64) async throws
}

/// The engine's maintenance: cleanup through the snapshot store, backups and checks of its history.
public struct EngineMaintenance: MaintenanceWork {
    public let store: SnapshotStore

    public init(store: SnapshotStore) {
        self.store = store
    }

    public func cleanup(license: LicenseStatus) async throws -> CleanupReport {
        try await store.cleanup(license: license)
    }

    public func newestBackup() async throws -> Date? {
        let directory = store.locations.backupsDirectory
        return try await StoreFiles.perform { try HistoryBackups.list(in: directory).first?.takenAt }
    }

    public func makeBackup() async throws {
        try await store.journal.makeBackup(in: store.locations.backupsDirectory)
    }

    public func integrityCheck() async throws -> [String] {
        try await store.journal.integrityCheck()
    }

    public func freeSpace() async throws -> Int64 {
        let path = store.locations.storeRoot.path
        return try await StoreFiles.perform {
            var info = statfs()
            guard statfs(path, &info) == 0 else { throw StoreFiles.Problem.system("statfs", path: path, errno: errno) }
            return Int64(info.f_bavail) * Int64(info.f_bsize)
        }
    }

    public func raiseDiskLow(freeBytes: Int64) async throws {
        try await store.journal.raiseAlert(.diskLow, details: ["free_bytes": freeBytes])
    }
}

/// When maintenance last ran, kept in `maintenance.json` in the data folder (written atomically).
/// A missing or unreadable file only makes the jobs run again, which is safe.
struct MaintenanceState: Codable, Equatable {
    var lastCleanup: Date?
    var lastLowSpaceCleanup: Date?
    var lastIntegrityCheck: Date?
}

/// Decides when maintenance runs and runs it; the agent calls `tick` every few minutes.
/// - Cleanup daily, and early (at most hourly) while the store's volume has under 2 GB free. The
///   `disk_low` alert is raised every time low space is seen, whether or not cleanup frees anything.
/// - A backup after a successful cleanup, when the newest backup is over a day old.
/// - The full integrity check weekly, once nothing was captured for 10 minutes; after 8 days it runs
///   anyway. A failed check stops the tick (no cleanup, no backup of the damaged history) and is
///   returned, so the agent recovers the history; its time is not saved, so the recovered history
///   is checked at the next tick.
/// - A time saved in the future (the clock went back) is reset to now: a job then waits its full
///   interval, never runs twice in a row.
public actor MaintenanceScheduler {
    public struct Timing: Sendable {
        public var cleanupInterval: TimeInterval = 86_400
        public var lowSpaceInterval: TimeInterval = 3_600
        public var lowSpaceThreshold: Int64 = 2 * 1_024 * 1_024 * 1_024
        public var backupInterval: TimeInterval = 86_400
        public var integrityInterval: TimeInterval = 7 * 86_400
        public var integrityForcedAfter: TimeInterval = 8 * 86_400
        public var idleBefore: TimeInterval = 600

        public init() {}
    }

    public struct Tick: Sendable, Equatable {
        public var freeBytes: Int64?
        public var diskLow = false
        public var cleanup: CleanupReport?
        public var backedUp = false
        public var integrity: [String]?
        /// The integrity check failed: the history needs recovery.
        public var damaged: Bool { integrity.map { $0 != ["ok"] } ?? false }
    }

    private let work: any MaintenanceWork
    private let clock: any WallClock
    private let stateURL: URL
    private let timing: Timing
    private let license: @Sendable () async -> LicenseStatus
    private let lastActivity: @Sendable () async -> Date?

    /// `license` gives the license status at each cleanup; `lastActivity` the time of the last
    /// capture (nil: none), for the integrity check to wait for a quiet moment.
    public init(work: any MaintenanceWork, clock: any WallClock, stateURL: URL, timing: Timing = Timing(),
                license: @escaping @Sendable () async -> LicenseStatus,
                lastActivity: @escaping @Sendable () async -> Date?) {
        self.work = work
        self.clock = clock
        self.stateURL = stateURL
        self.timing = timing
        self.license = license
        self.lastActivity = lastActivity
    }

    public static func stateURL(in locations: EngineLocations) -> URL {
        locations.root.appendingPathComponent("maintenance.json", isDirectory: false)
    }

    public func tick() async throws -> Tick {
        let now = clock.now()
        var state = try await loadState()
        var changed = false
        for keyPath in [\MaintenanceState.lastCleanup, \.lastLowSpaceCleanup, \.lastIntegrityCheck]
        where state[keyPath: keyPath].map({ $0 > now }) == true {
            state[keyPath: keyPath] = now
            changed = true
        }
        var tick = Tick()

        // The integrity check first: nothing else runs on a damaged history.
        if integrityDue(state, now: now, idleSince: await lastActivity()) {
            let result = try await work.integrityCheck()
            tick.integrity = result
            if result != ["ok"] {
                maintenanceLog.error("integrity check failed")
                if changed { try await saveState(state) }
                return tick
            }
            state.lastIntegrityCheck = now
            changed = true
        }

        let free = try await work.freeSpace()
        tick.freeBytes = free
        tick.diskLow = free < timing.lowSpaceThreshold
        // On a full disk the history may refuse the alert, and the state file may not be
        // written: neither may stop the cleanup that frees space. The alert is tried again after
        // it, and a second failure is thrown at the end.
        var alertFailure: (any Error)?
        if tick.diskLow {
            do { try await work.raiseDiskLow(freeBytes: free) } catch {
                maintenanceLog.error("disk_low alert not recorded: \(String(describing: error), privacy: .public)")
                alertFailure = error
            }
        }

        let dailyDue = state.lastCleanup.map { now.timeIntervalSince($0) >= timing.cleanupInterval } ?? true
        let lowSpaceDue = tick.diskLow
            && (state.lastLowSpaceCleanup.map { now.timeIntervalSince($0) >= timing.lowSpaceInterval } ?? true)
        if dailyDue || lowSpaceDue {
            // Saved before running: a cleanup that fails or is interrupted is not retried at once.
            if dailyDue { state.lastCleanup = now }
            if tick.diskLow { state.lastLowSpaceCleanup = now }
            do { try await saveState(state) } catch where tick.diskLow {
                // Not saved: the next tick may clean up early again, which is safe.
                maintenanceLog.error("maintenance times not saved: \(String(describing: error), privacy: .public)")
            }
            changed = false
            tick.cleanup = try await work.cleanup(license: await license())
            if alertFailure != nil {
                let free = try await work.freeSpace()
                do {
                    if free < timing.lowSpaceThreshold { try await work.raiseDiskLow(freeBytes: free) }
                    alertFailure = nil
                } catch {
                    alertFailure = error
                }
            }
            if try await work.newestBackup().map({ now.timeIntervalSince($0) >= timing.backupInterval || $0 > now }) ?? true {
                try await work.makeBackup()
                tick.backedUp = true
            }
        }
        if changed { try await saveState(state) }
        if let alertFailure { throw alertFailure }
        return tick
    }

    private func integrityDue(_ state: MaintenanceState, now: Date, idleSince: Date?) -> Bool {
        guard let last = state.lastIntegrityCheck else { return isIdle(now: now, lastActivity: idleSince) }
        let age = now.timeIntervalSince(last)
        if age >= timing.integrityForcedAfter { return true }
        return age >= timing.integrityInterval && isIdle(now: now, lastActivity: idleSince)
    }

    private func isIdle(now: Date, lastActivity: Date?) -> Bool {
        guard let lastActivity else { return true }
        return now.timeIntervalSince(lastActivity) >= timing.idleBefore
    }

    private func loadState() async throws -> MaintenanceState {
        let url = stateURL
        return try await StoreFiles.perform {
            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch CocoaError.fileReadNoSuchFile {
                return MaintenanceState()
            }
            do {
                return try JSONDecoder().decode(MaintenanceState.self, from: data)
            } catch {
                // Only makes the jobs run again: safe.
                maintenanceLog.error("unreadable maintenance state, starting afresh: \(String(describing: error), privacy: .private)")
                return MaintenanceState()
            }
        }
    }

    private func saveState(_ state: MaintenanceState) async throws {
        let url = stateURL
        let data = try JSONEncoder().encode(state)
        try await StoreFiles.perform { try data.write(to: url, options: .atomic) }
    }
}
