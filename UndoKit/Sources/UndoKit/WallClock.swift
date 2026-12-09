import Foundation

/// Source of the current wall-clock time. Injected so retention and time-based restore can be tested
/// with a simulated clock (UndoTestSupport's `TestWallClock`).
public protocol WallClock: Sendable {
    func now() -> Date
}

public struct SystemWallClock: WallClock {
    public init() {}

    public func now() -> Date {
        Date()
    }
}
