import Testing

/// Gives a suite (or a single test) its own temporary APFS volume, destroyed afterwards even when
/// tests fail. Inside, `TemporaryAPFSVolume.requireCurrent()` returns it. Tests in a suite share the
/// volume and run in parallel, so each should work in its own `makeScratchDirectory()`.
public struct TemporaryAPFSVolumeTrait: SuiteTrait, TestTrait, TestScoping {
    let sizeMegabytes: Int
    var caseSensitive = false

    public var isRecursive: Bool { false }

    public func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? {
        // Suites: once around the whole suite. Test functions: once per test case.
        test.isSuite ? (testCase == nil ? self : nil) : (testCase != nil ? self : nil)
    }

    public func provideScope(
        for test: Test, testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        let volume = try await TemporaryAPFSVolume.create(sizeMegabytes: sizeMegabytes, caseSensitive: caseSensitive)
        do {
            try await TemporaryAPFSVolume.$current.withValue(volume) {
                try await function()
            }
        } catch {
            try? await volume.destroy()
            throw error
        }
        try await volume.destroy()
    }
}

extension Trait where Self == TemporaryAPFSVolumeTrait {
    /// A temporary APFS volume for the suite or test (200 MB sparse image).
    public static var temporaryAPFSVolume: Self { .init(sizeMegabytes: 200) }

    public static func temporaryAPFSVolume(sizeMegabytes: Int = 200, caseSensitive: Bool = false) -> Self {
        .init(sizeMegabytes: sizeMegabytes, caseSensitive: caseSensitive)
    }
}
