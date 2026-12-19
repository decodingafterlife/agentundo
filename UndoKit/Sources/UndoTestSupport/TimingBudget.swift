import Darwin
import Foundation
import os
import Testing

/// Speed limits checked against CPU time (user + system), not wall-clock time.
///
/// Shared CI runners have slow, uneven disks: they inflate wall time by 5-10x for reasons that say
/// nothing about our code (the 10,000-file baseline took 1.2 s locally, 2-5 s on CI, and 10-30 s on
/// a bad runner). CPU time counts only the work done, so it is the steadier measure of whether the
/// code got slower. What CPU time cannot see (waiting on a lock, a sleep, a flush per file) is caught
/// by a generous wall-clock backstop, meant only for hangs.
///
/// An attempt that goes over a CPU limit is run once more, from the start, and the test fails only
/// if both attempts go over: a real slowdown is slow every time. A wall-clock backstop exceeded fails
/// at once. Every attempt prints its CPU and wall times.
///
/// Tests of a deadline (a hook that must give up after 150 ms, an XPC call that must time out) do not
/// use this: there the waiting is what is measured, and it costs no CPU time.
public enum TimingBudget {
    /// One limit, checked on a statistic of the samples recorded under its name.
    public struct Limit: Sendable {
        public enum Statistic: Sendable, CustomStringConvertible {
            /// The largest sample (a single measurement is its own maximum).
            case max
            /// The 95th percentile (nearest rank), for many small measurements.
            case p95

            public var description: String {
                switch self {
                case .max: "max"
                case .p95: "p95"
                }
            }
        }

        public var cpu: Duration
        public var wallBackstop: Duration
        public var statistic: Statistic

        /// The backstop defaults to 20 times the CPU limit, at least 10 s and at most 120 s: far past
        /// any slow disk, still well inside the suite's 5-minute limit.
        public init(cpu: Duration, wallBackstop: Duration? = nil, statistic: Statistic = .max) {
            self.cpu = cpu
            self.wallBackstop = wallBackstop ?? Swift.min(Swift.max(cpu * 20, .seconds(10)), .seconds(120))
            self.statistic = statistic
        }
    }

    /// Runs `attempt` with a fresh meter, checks every limit and, if any CPU limit was exceeded,
    /// runs `attempt` once more. `attempt` must do its own setup, so a second run starts clean.
    public static func check(
        _ limits: [String: Limit],
        sourceLocation: SourceLocation = #_sourceLocation,
        isolation: isolated (any Actor)? = #isolation,
        _ attempt: (TimingMeter) async throws -> Void
    ) async throws {
        let first = TimingMeter()
        try await attempt(first)
        let over = evaluate(limits, meter: first, attempt: 1, sourceLocation: sourceLocation)
        guard !over.isEmpty else { return }
        print("timing: over the CPU limit on the first attempt (\(over.sorted().joined(separator: ", "))): running again")
        let second = TimingMeter()
        try await attempt(second)
        let stillOver = evaluate(limits, meter: second, attempt: 2, sourceLocation: sourceLocation)
        for name in over.intersection(stillOver).sorted() {
            let limit = limits[name]!
            Issue.record("""
                \(name): \(limit.statistic) CPU time \(format(first.statistic(name, limit.statistic)!.cpu)) and \
                \(format(second.statistic(name, limit.statistic)!.cpu)) on two attempts, limit \(format(limit.cpu))
                """, sourceLocation: sourceLocation)
        }
    }

    /// Prints each limit's figures, records an issue for a missing measurement or an exceeded
    /// backstop, and returns the names over their CPU limit.
    static func evaluate(_ limits: [String: Limit], meter: TimingMeter, attempt: Int,
                         sourceLocation: SourceLocation) -> Set<String> {
        var over: Set<String> = []
        for (name, limit) in limits.sorted(by: { $0.key < $1.key }) {
            let samples = meter.samples(name)
            guard let value = meter.statistic(name, limit.statistic) else {
                Issue.record("\(name): nothing was measured", sourceLocation: sourceLocation)
                continue
            }
            let user = samples.reduce(Duration.zero) { $0 + $1.user }
            let system = samples.reduce(Duration.zero) { $0 + $1.system }
            let of = samples.count == 1 ? "" : " (\(limit.statistic) of \(samples.count); all: user \(format(user)), sys \(format(system)))"
            let split = samples.count == 1 ? " (user \(format(user)), sys \(format(system)))" : ""
            print("timing \(name), attempt \(attempt): CPU \(format(value.cpu))\(split) [limit \(format(limit.cpu))], "
                  + "wall \(format(value.wall)) [backstop \(format(limit.wallBackstop))]\(of)")
            if value.wall > limit.wallBackstop {
                Issue.record("\(name): wall time \(format(value.wall)) is past the \(format(limit.wallBackstop)) backstop (a hang?)",
                             sourceLocation: sourceLocation)
            }
            if value.cpu > limit.cpu { over.insert(name) }
        }
        return over
    }

    static func format(_ duration: Duration) -> String {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return seconds < 1 ? String(format: "%.1f ms", seconds * 1000) : String(format: "%.3f s", seconds)
    }
}

/// One measurement: CPU time split into user and system, and wall-clock time.
public struct TimingSample: Sendable, Equatable {
    public var user: Duration
    public var system: Duration
    public var wall: Duration
    public var cpu: Duration { user + system }

    public init(user: Duration, system: Duration, wall: Duration) {
        self.user = user
        self.system = system
        self.wall = wall
    }
}

/// Collects named samples for `TimingBudget.check`.
public final class TimingMeter: Sendable {
    private let recorded = OSAllocatedUnfairLock<[String: [TimingSample]]>(initialState: [:])

    public init() {}

    /// Measures synchronous work by the CPU time of the calling thread (Mach thread times): exact,
    /// and unaffected by tests running in parallel. Use it only for work done on this thread.
    public func measureOnThread<T>(_ name: String, _ body: () throws -> T) throws -> T {
        let cpuStart = try CPUTimes.thread()
        let wallStart = ContinuousClock.now
        let result = try body()
        let wall = ContinuousClock.now - wallStart
        let cpuEnd = try CPUTimes.thread()
        record(name, TimingSample(user: cpuEnd.user - cpuStart.user, system: cpuEnd.system - cpuStart.system, wall: wall))
        return result
    }

    /// Measures asynchronous work by the CPU time of the whole process (`getrusage(RUSAGE_SELF)`),
    /// as engine work runs on its own queues. Other work in the process counts too: CI runs the
    /// integration tests one at a time, and timed tests take the exclusive-work gate.
    public func measure<T>(_ name: String, isolation: isolated (any Actor)? = #isolation,
                           _ body: () async throws -> T) async throws -> T {
        let cpuStart = try CPUTimes.process()
        let wallStart = ContinuousClock.now
        let result = try await body()
        let wall = ContinuousClock.now - wallStart
        let cpuEnd = try CPUTimes.process()
        record(name, TimingSample(user: cpuEnd.user - cpuStart.user, system: cpuEnd.system - cpuStart.system, wall: wall))
        return result
    }

    public func record(_ name: String, _ sample: TimingSample) {
        recorded.withLock { $0[name, default: []].append(sample) }
    }

    public func samples(_ name: String) -> [TimingSample] {
        recorded.withLock { $0[name] ?? [] }
    }

    /// The statistic of the samples' CPU times and, ranked separately, of their wall times, so a
    /// slow disk on one sample and heavy CPU on another are both seen.
    func statistic(_ name: String, _ statistic: TimingBudget.Limit.Statistic) -> (cpu: Duration, wall: Duration)? {
        let samples = samples(name)
        guard !samples.isEmpty else { return nil }
        func pick(_ values: [Duration]) -> Duration {
            let sorted = values.sorted()
            switch statistic {
            case .max: return sorted.last!
            case .p95: return sorted[Swift.max(0, Int((0.95 * Double(sorted.count)).rounded(.up)) - 1)]
            }
        }
        return (pick(samples.map(\.cpu)), pick(samples.map(\.wall)))
    }
}

enum CPUTimes {
    struct Failed: Error, CustomStringConvertible {
        var call: String
        var code: Int32
        var description: String { "\(call) failed: \(code)" }
    }

    static func process() throws -> (user: Duration, system: Duration) {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw Failed(call: "getrusage", code: errno) }
        return (duration(usage.ru_utime), duration(usage.ru_stime))
    }

    static func thread() throws -> (user: Duration, system: Duration) {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        // pthread_mach_thread_np returns the thread's port without adding a reference (unlike
        // mach_thread_self), so there is nothing to deallocate.
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(pthread_mach_thread_np(pthread_self()), thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { throw Failed(call: "thread_info", code: result) }
        return (duration(info.user_time), duration(info.system_time))
    }

    private static func duration(_ value: timeval) -> Duration {
        .seconds(Int64(value.tv_sec)) + .microseconds(Int64(value.tv_usec))
    }

    private static func duration(_ value: time_value_t) -> Duration {
        .seconds(Int64(value.seconds)) + .microseconds(Int64(value.microseconds))
    }
}
