import Testing

/// Runs each test of a suite (or a single test) through `ExclusiveTestWork`, for tests whose whole
/// body is heavy disk work or depends on timing: real FSEvents streams with settle windows, many
/// baselines on a sparse image. They then never run beside a timed section, nor it beside them.
///
/// The gate is taken per test case, never around a whole suite: a suite holding it would wait
/// forever for its own tests. A test under this trait must not call `ExclusiveTestWork.run` itself.
public struct ExclusiveTestWorkTrait: SuiteTrait, TestTrait, TestScoping {
    public var isRecursive: Bool { true }

    public func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? {
        test.isSuite || testCase == nil ? nil : self
    }

    public func provideScope(
        for test: Test, testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        try await ExclusiveTestWork.run { try await function() }
    }
}

extension Trait where Self == ExclusiveTestWorkTrait {
    /// Each test runs while no other `ExclusiveTestWork` section runs.
    public static var exclusiveTestWork: Self { .init() }
}
