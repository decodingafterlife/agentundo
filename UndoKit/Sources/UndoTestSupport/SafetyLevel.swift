import Foundation

/// How hard the safety tests push: `push` (the default, every CI run) or `nightly` (the scheduled
/// run, from `UNDO_SAFETY_LEVEL=nightly`), which uses bigger trees, more seeds and every kill point.
public enum SafetyLevel: String, Sendable {
    case push
    case nightly

    /// The level from `UNDO_SAFETY_LEVEL`. Throws for an unknown value: a typo must not quietly run
    /// the small tests in the nightly job.
    public static func current() throws -> SafetyLevel {
        guard let text = ProcessInfo.processInfo.environment["UNDO_SAFETY_LEVEL"], !text.isEmpty else { return .push }
        guard let level = SafetyLevel(rawValue: text) else { throw Unknown(value: text) }
        return level
    }

    /// `push` on every run, `nightly` in the scheduled one.
    public func pick<T>(push: T, nightly: T) -> T { self == .push ? push : nightly }

    public struct Unknown: Error, CustomStringConvertible {
        public var value: String
        public var description: String { "UNDO_SAFETY_LEVEL=\(value): expected push or nightly" }
    }
}
