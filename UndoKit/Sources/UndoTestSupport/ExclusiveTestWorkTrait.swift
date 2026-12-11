import Testing

/// Runs each test of a suite (or a single test) through `ExclusiveTestWork`, for tests whose whole
/// body is heavy disk work or depends on timing but that use no temporary volume (those are gated by
/// `.temporaryAPFSVolume` already): real FSEvents streams on the startup volume, killed helpers. They
/// then never run beside a timed section, nor it beside them.
///
/// The gate is taken per test case, never around a whole suite, so a suite's tests also take turns.
/// The gate is reentrant: such a test may still call `ExclusiveTestWork.run`.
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
