import Foundation
import Testing

/// Gives a suite (or a single test) its own temporary APFS volume, destroyed afterwards even when
/// tests fail. Inside, `TemporaryAPFSVolume.requireCurrent()` returns it. Tests in a suite share the
/// volume, so each should work in its own `makeScratchDirectory()`.
///
/// Every test case on the volume also runs through `ExclusiveTestWork`: work on a sparse disk image
/// (clones, a barrier per database commit) is heavy, and ungated it once made a timed test 5-14x
/// slower on CI. Implied rather than a separate trait to remember.
public struct TemporaryAPFSVolumeTrait: SuiteTrait, TestTrait, TestScoping {
    let sizeMegabytes: Int
    var caseSensitive = false
    /// Tells this trait (inherited by a suite's tests) from one written on a test itself, which
    /// gets its own volume.
    let id = UUID()

    /// The trait whose volume is `TemporaryAPFSVolume.current`.
    @TaskLocal private static var owner: UUID?

    /// Recursive so the gate reaches every test case of a suite.
    public var isRecursive: Bool { true }

    public func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? {
        // Suites: the volume, once around the whole suite. Test functions: once per test case, the
        // gate, and a volume of its own if the trait was written on the test.
        test.isSuite ? (testCase == nil ? self : nil) : (testCase != nil ? self : nil)
    }

    public func provideScope(
        for test: Test, testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        let inherited = Self.owner == id  // reached through the suite that created the volume
        if test.isSuite {
            if inherited { return try await function() }
            try await withVolume(function)
        } else if inherited {
            try await ExclusiveTestWork.run { try await function() }
        } else {
            try await ExclusiveTestWork.run { try await withVolume(function) }
        }
    }

    private func withVolume(_ function: @Sendable () async throws -> Void) async throws {
        let volume = try await TemporaryAPFSVolume.create(sizeMegabytes: sizeMegabytes, caseSensitive: caseSensitive)
        do {
            try await TemporaryAPFSVolume.$current.withValue(volume) {
                try await Self.$owner.withValue(id) { try await function() }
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
