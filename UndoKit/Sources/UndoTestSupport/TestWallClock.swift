import Foundation
import os
import UndoKit

/// A wall clock that only moves when a test moves it.
public final class TestWallClock: WallClock {
    private let state: OSAllocatedUnfairLock<Date>

    public init(_ start: Date = Date(timeIntervalSince1970: 1_796_000_000)) {
        state = OSAllocatedUnfairLock(initialState: start)
    }

    public func now() -> Date {
        state.withLock { $0 }
    }

    public func set(_ date: Date) {
        state.withLock { $0 = date }
    }

    public func advance(by interval: TimeInterval) {
        state.withLock { $0 = $0.addingTimeInterval(interval) }
    }
}
