/// Runs heavy or timed test sections one at a time across the test process.
///
/// Tests run in parallel. A test that checks how fast something is measures nothing useful while
/// another test floods the disk beside it: on a 3-core CI runner, the 100k-entry history queries ran
/// 100 times slower while the snapshot store tests wrote and copied thousands of files. Sections that
/// do heavy disk work (seeding big histories, writing thousands of files or 100 MB) and sections that
/// measure time take turns through this gate; everything else keeps running in parallel.
public enum ExclusiveTestWork {
    private actor Gate {
        private var busy = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func enter() async {
            guard busy else { busy = true; return }
            await withCheckedContinuation { waiting.append($0) }  // `busy` stays true for us
        }

        func leave() {
            if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
        }
    }

    private static let gate = Gate()

    /// Runs `body` while no other section given to `run` is running.
    public static func run<T>(_ body: () async throws -> T) async rethrows -> T {
        await gate.enter()
        do {
            let result = try await body()
            await gate.leave()
            return result
        } catch {
            await gate.leave()
            throw error
        }
    }
}
