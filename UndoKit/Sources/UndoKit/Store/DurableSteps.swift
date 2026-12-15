import GRDB
import os

/// Test-only: a function called after each durable step of the engine, so a test helper can kill
/// itself with SIGKILL at exactly the n-th one, with no race. The steps: an item copied into a
/// snapshot (`copy`), a snapshot published (`publish`), a transaction committed (`commit`), a
/// temporary item a restore cloned (`restore-clone`), a change a restore made to the folder
/// (`restore`), a copy deleted from the store (`delete`). Never installed in the agent: then a step
/// costs one lock read, and no transaction observer is added.
package enum DurableSteps {
    private static let observer = OSAllocatedUnfairLock<(@Sendable (String) -> Void)?>(initialState: nil)

    /// Install before opening the history: commits are observed on connections opened after it.
    package static func install(_ observer: @escaping @Sendable (String) -> Void) {
        self.observer.withLock { $0 = observer }
    }

    static var isInstalled: Bool { observer.withLock { $0 != nil } }

    static func passed(_ step: String) {
        observer.withLock { $0 }?(step)
    }
}

/// Reports every commit of the history's writer as a durable step (installed only with
/// `DurableSteps`).
final class CommitSteps: TransactionObserver {
    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
    func databaseDidChange(with event: DatabaseEvent) {}
    func databaseDidCommit(_ db: Database) { DurableSteps.passed("commit") }
    func databaseDidRollback(_ db: Database) {}
}
