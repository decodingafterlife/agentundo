import Foundation
import os
import Testing
import UndoTestSupport

@Suite("Test gate", .timeLimit(.minutes(5)))
struct ExclusiveTestWorkTests {
    @Test("outside the gate nothing holds it; inside, nested sections and child tasks run at once")
    func reentrant() async throws {
        #expect(!ExclusiveTestWork.isHeld)
        let value = try await ExclusiveTestWork.run {
            #expect(ExclusiveTestWork.isHeld)
            async let child = ExclusiveTestWork.run { ExclusiveTestWork.isHeld }
            let nested = try await ExclusiveTestWork.run { () async throws -> Int in
                try await ExclusiveTestWork.run { 42 }
            }
            #expect(await child)
            return nested
        }
        #expect(value == 42)
        #expect(!ExclusiveTestWork.isHeld)
    }

    @Test("separate sections never overlap")
    func exclusive() async {
        let state = OSAllocatedUnfairLock(initialState: (inside: 0, most: 0))
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    await ExclusiveTestWork.run {
                        state.withLock { $0.inside += 1; $0.most = max($0.most, $0.inside) }
                        try? await Task.sleep(for: .milliseconds(5))
                        state.withLock { $0.inside -= 1 }
                    }
                }
            }
        }
        #expect(state.withLock { $0.most } == 1)
    }
}
