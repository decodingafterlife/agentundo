import Foundation
import os
import Testing
@testable import UndoKit
import UndoTestSupport

/// Records what the scheduler asked for; answers are set by the test.
final class RecordingWork: MaintenanceWork {
    struct Answers {
        var free: Int64 = 100 * 1_024 * 1_024 * 1_024
        var integrity = ["ok"]
        var newestBackup: Date?
        /// How many `raiseDiskLow` calls fail (a full disk refusing the history write).
        var diskLowFailures = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: (answers: Answers(), calls: [String]()))
    private let clock: TestWallClock

    init(clock: TestWallClock) {
        self.clock = clock
    }

    var calls: [String] { state.withLock { $0.calls } }
    func set(_ change: @Sendable (inout Answers) -> Void) { state.withLock { change(&$0.answers) } }
    func clearCalls() { state.withLock { $0.calls = [] } }
    private func record(_ call: String) { state.withLock { $0.calls.append(call) } }

    func cleanup(license: LicenseStatus) async throws -> CleanupReport {
        record("cleanup \(license.retentionTier)")
        return CleanupReport(license: license, tier: license.retentionTier, cutoff: clock.now())
    }

    func newestBackup() async throws -> Date? { state.withLock { $0.answers.newestBackup } }

    func makeBackup() async throws {
        record("backup")
        let now = clock.now()
        state.withLock { $0.answers.newestBackup = now }
    }

    func integrityCheck() async throws -> [String] {
        record("integrity")
        return state.withLock { $0.answers.integrity }
    }

    func freeSpace() async throws -> Int64 { state.withLock { $0.answers.free } }

    func raiseDiskLow(freeBytes: Int64) async throws {
        record("disk_low")
        let fail = state.withLock { state in
            guard state.answers.diskLowFailures > 0 else { return false }
            state.answers.diskLowFailures -= 1
            return true
        }
        if fail { throw POSIXError(.ENOSPC) }
    }
}

@Suite("Maintenance schedule", .timeLimit(.minutes(5)))
struct MaintenanceSchedulerTests {
    private struct Setup {
        let clock = TestWallClock()
        let work: RecordingWork
        let directory: URL
        let activity = OSAllocatedUnfairLock<Date?>(initialState: nil)
        let license = OSAllocatedUnfairLock<LicenseStatus>(initialState: .noKey)

        init() throws {
            work = RecordingWork(clock: clock)
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("maintenance-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        var stateURL: URL { directory.appendingPathComponent("maintenance.json") }

        func scheduler() -> MaintenanceScheduler {
            let activity = activity, license = license
            return MaintenanceScheduler(work: work, clock: clock, stateURL: stateURL,
                                        license: { license.withLock { $0 } }, lastActivity: { activity.withLock { $0 } })
        }

        func advance(hours: Double) { clock.advance(by: hours * 3_600) }
        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    @Test("cleanup runs daily, a backup follows when the newest is over a day old, and the times survive a restart")
    func daily() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        _ = try await setup.scheduler().tick()
        #expect(setup.work.calls == ["integrity", "cleanup free", "backup"])

        setup.work.clearCalls()
        setup.advance(hours: 23)
        _ = try await setup.scheduler().tick()  // a new scheduler: what it knows comes from maintenance.json
        #expect(setup.work.calls.isEmpty)

        setup.advance(hours: 1)
        _ = try await setup.scheduler().tick()
        #expect(setup.work.calls == ["cleanup free", "backup"])

        // A backup made less than a day ago (by another path) is not repeated.
        setup.work.clearCalls()
        setup.advance(hours: 24)
        setup.work.set { $0.newestBackup = setup.clock.now().addingTimeInterval(-3_600) }
        _ = try await setup.scheduler().tick()
        #expect(setup.work.calls == ["cleanup free"])
    }

    @Test("cleanup gets the license status: no key is Free, an unverifiable key keeps the Pro window", .safety("M24"))
    func licenseTiers() async throws {
        #expect(LicenseStatus.noKey.retentionTier == .free)
        #expect(LicenseStatus.unverified.retentionTier == .pro)
        #expect(LicenseStatus.confirmed(.free).retentionTier == .free)
        #expect(LicenseStatus.confirmed(.pro).retentionTier == .pro)
        let setup = try Setup()
        defer { setup.remove() }
        setup.license.withLock { $0 = .unverified }
        _ = try await setup.scheduler().tick()
        #expect(setup.work.calls.contains("cleanup pro"))
    }

    @Test("the weekly integrity check waits until nothing was captured for 10 minutes, and runs anyway after 8 days")
    func weeklyIntegrity() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        let scheduler = setup.scheduler()
        _ = try await scheduler.tick()
        #expect(setup.work.calls.first == "integrity")

        setup.work.clearCalls()
        setup.advance(hours: 7 * 24)
        setup.activity.withLock { $0 = setup.clock.now().addingTimeInterval(-60) }  // busy
        _ = try await scheduler.tick()
        #expect(!setup.work.calls.contains("integrity"))

        setup.advance(hours: 0.25)  // 15 minutes later, nothing captured since
        _ = try await scheduler.tick()
        #expect(setup.work.calls.contains("integrity"))

        setup.work.clearCalls()
        setup.advance(hours: 8 * 24)
        setup.activity.withLock { $0 = setup.clock.now() }  // still busy, but 8 days passed
        _ = try await scheduler.tick()
        #expect(setup.work.calls.contains("integrity"))
    }

    @Test("a failed integrity check stops the tick: no cleanup, no backup; the recovered history is checked at the next tick", .safety("M30"))
    func failedIntegrity() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        setup.work.set { $0.integrity = ["row 3 missing from index"] }
        let tick = try await setup.scheduler().tick()
        #expect(tick.damaged)
        #expect(setup.work.calls == ["integrity"])

        setup.work.clearCalls()
        setup.work.set { $0.integrity = ["ok"] }
        setup.advance(hours: 0.1)
        let next = try await setup.scheduler().tick()
        #expect(!next.damaged)
        #expect(setup.work.calls == ["integrity", "cleanup free", "backup"])
    }

    @Test("under 2 GB free: the disk_low alert at every tick, even when cleanup frees nothing; an early cleanup at most hourly", .safety("M29", "R6"))
    func lowSpace() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        let scheduler = setup.scheduler()
        _ = try await scheduler.tick()
        setup.work.clearCalls()

        setup.work.set { $0.free = 1_024 * 1_024 * 1_024 }
        setup.advance(hours: 2)
        let first = try await scheduler.tick()
        #expect(first.diskLow)
        #expect(setup.work.calls == ["disk_low", "cleanup free"])

        setup.work.clearCalls()
        setup.advance(hours: 0.5)
        _ = try await scheduler.tick()
        #expect(setup.work.calls == ["disk_low"])  // alert again, no cleanup within the hour

        setup.work.clearCalls()
        setup.advance(hours: 0.5)
        _ = try await scheduler.tick()
        #expect(setup.work.calls == ["disk_low", "cleanup free"])

        setup.work.clearCalls()
        setup.work.set { $0.free = 50 * 1_024 * 1_024 * 1_024 }
        setup.advance(hours: 0.5)
        let fine = try await scheduler.tick()
        #expect(!fine.diskLow)
        #expect(setup.work.calls.isEmpty)
    }

    @Test("on a full disk the alert and the state file may fail: the early cleanup still runs, the alert is tried again after it, and a second failure is thrown", .safety("M29", "M83"))
    func lowSpaceOnFullDisk() async throws {
        let setup = try Setup()
        defer {
            chmod(setup.directory.path, 0o700)
            setup.remove()
        }
        let scheduler = setup.scheduler()
        _ = try await scheduler.tick()
        setup.work.clearCalls()
        setup.work.set {
            $0.free = 1_024
            $0.diskLowFailures = 1
        }
        // The state file cannot be written either.
        #expect(chmod(setup.directory.path, 0o500) == 0)
        setup.advance(hours: 2)
        let first = try await scheduler.tick()
        #expect(first.diskLow)
        #expect(setup.work.calls == ["disk_low", "cleanup free", "disk_low"])

        setup.work.clearCalls()
        setup.work.set { $0.diskLowFailures = 2 }
        setup.advance(hours: 2)
        await #expect(throws: POSIXError.self) { _ = try await scheduler.tick() }
        #expect(setup.work.calls == ["disk_low", "cleanup free", "disk_low"])
    }

    @Test("a clock that goes back never makes a job run twice in a row; it waits its full interval from then")
    func clockGoesBack() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        setup.advance(hours: 10 * 24)
        _ = try await setup.scheduler().tick()
        setup.work.clearCalls()

        setup.clock.advance(by: -5 * 86_400)  // back five days
        _ = try await setup.scheduler().tick()
        #expect(setup.work.calls.isEmpty)
        setup.advance(hours: 23)
        _ = try await setup.scheduler().tick()
        #expect(setup.work.calls.isEmpty)
        setup.advance(hours: 1)
        _ = try await setup.scheduler().tick()
        #expect(setup.work.calls == ["cleanup free", "backup"])
    }

    @Test("an unreadable maintenance.json only makes the jobs run again")
    func unreadableState() async throws {
        let setup = try Setup()
        defer { setup.remove() }
        _ = try await setup.scheduler().tick()
        try Data("not json".utf8).write(to: setup.stateURL)
        setup.work.clearCalls()
        setup.advance(hours: 1)
        _ = try await setup.scheduler().tick()
        #expect(setup.work.calls.contains("cleanup free"))
        let saved = try JSONDecoder().decode(MaintenanceState.self, from: Data(contentsOf: setup.stateURL))
        #expect(saved.lastCleanup == setup.clock.now())
    }
}
