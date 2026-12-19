import Darwin
import Foundation
import Testing
import UndoTestSupport

@Suite("Timing budgets", .timeLimit(.minutes(5)))
struct TimingBudgetTests {
    private static func sample(cpuMilliseconds: Int, wallMilliseconds: Int) -> TimingSample {
        TimingSample(user: .milliseconds(cpuMilliseconds), system: .zero, wall: .milliseconds(wallMilliseconds))
    }

    @Test("a CPU limit exceeded on the first attempt only passes after one re-run")
    func overOnce() async throws {
        var attempts = 0
        try await TimingBudget.check(["work": .init(cpu: .milliseconds(100))]) { meter in
            attempts += 1
            meter.record("work", Self.sample(cpuMilliseconds: attempts == 1 ? 500 : 50, wallMilliseconds: 600))
        }
        #expect(attempts == 2)
    }

    @Test("a CPU limit exceeded on both attempts fails")
    func overTwice() async throws {
        var attempts = 0
        try await withKnownIssue {
            try await TimingBudget.check(["work": .init(cpu: .milliseconds(100))]) { meter in
                attempts += 1
                meter.record("work", Self.sample(cpuMilliseconds: 500, wallMilliseconds: 600))
            }
        }
        #expect(attempts == 2)
    }

    @Test("within the CPU limit: one attempt, however long the wall time short of the backstop")
    func slowDiskPasses() async throws {
        var attempts = 0
        try await TimingBudget.check(["work": .init(cpu: .seconds(1))]) { meter in
            attempts += 1
            meter.record("work", Self.sample(cpuMilliseconds: 400, wallMilliseconds: 9_000))
        }
        #expect(attempts == 1)
    }

    @Test("a wall time past the backstop fails at once, without a re-run")
    func backstop() async throws {
        var attempts = 0
        try await withKnownIssue {
            try await TimingBudget.check(["work": .init(cpu: .seconds(1), wallBackstop: .seconds(2))]) { meter in
                attempts += 1
                meter.record("work", Self.sample(cpuMilliseconds: 10, wallMilliseconds: 3_000))
            }
        }
        #expect(attempts == 1)
    }

    @Test("a limit with nothing measured under its name fails")
    func nothingMeasured() async throws {
        try await withKnownIssue {
            try await TimingBudget.check(["work": .init(cpu: .seconds(1))]) { _ in }
        }
    }

    @Test("p95 ignores the slowest 5% of samples; max does not")
    func statistics() async throws {
        let samples = (1...100).map { Self.sample(cpuMilliseconds: $0 == 100 ? 900 : 10, wallMilliseconds: 10) }
        try await TimingBudget.check(["lookup": .init(cpu: .milliseconds(20), statistic: .p95)]) { meter in
            for sample in samples { meter.record("lookup", sample) }
        }
        try await withKnownIssue {
            try await TimingBudget.check(["lookup": .init(cpu: .milliseconds(20))]) { meter in
                for sample in samples { meter.record("lookup", sample) }
            }
        }
    }

    @Test("the default backstop is 20x the CPU limit, from 10 s to 120 s")
    func defaultBackstop() {
        #expect(TimingBudget.Limit(cpu: .milliseconds(50)).wallBackstop == .seconds(10))
        #expect(TimingBudget.Limit(cpu: .seconds(3)).wallBackstop == .seconds(60))
        #expect(TimingBudget.Limit(cpu: .seconds(15)).wallBackstop == .seconds(120))
    }

    /// Spins until this thread has used the given CPU time by the POSIX thread clock, a source
    /// independent of the Mach thread times and getrusage the meter reads: under load the spin
    /// takes longer, never less CPU.
    private static func spinThreadCPU(milliseconds: Int) {
        func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }
        let end = now() + UInt64(milliseconds) * 1_000_000
        while now() < end {}
    }

    @Test("thread CPU time counts work on the thread and not sleeping; process CPU time counts work on other threads")
    func measuresCPU() async throws {
        let meter = TimingMeter()
        try await offPool {
            try meter.measureOnThread("sleep") { usleep(200_000) }
            try meter.measureOnThread("spin") { Self.spinThreadCPU(milliseconds: 100) }
        }
        _ = try await meter.measure("other thread") {
            try await offPool { Self.spinThreadCPU(milliseconds: 100) }
        }
        let sleep = try #require(meter.samples("sleep").first)
        let spin = try #require(meter.samples("spin").first)
        let other = try #require(meter.samples("other thread").first)
        #expect(sleep.wall >= .milliseconds(200) && sleep.cpu < .milliseconds(50), "\(sleep)")
        #expect(spin.cpu >= .milliseconds(90), "\(spin)")
        #expect(other.cpu >= .milliseconds(90), "\(other)")
    }
}
