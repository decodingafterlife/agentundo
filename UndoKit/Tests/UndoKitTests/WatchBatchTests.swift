import Foundation
import Testing
@testable import UndoKit
import UndoTestSupport

private let root = "/Volumes/Work/project"
private let timing = WatchTiming(quiet: .milliseconds(1500), maximumDelay: .seconds(10), renameHold: .seconds(1))
private let start = ContinuousClock.now

private func at(_ seconds: Double) -> ContinuousClock.Instant { start + .milliseconds(Int(seconds * 1000)) }

private func event(_ relative: String, _ flags: FileEventFlags = [.itemModified, .itemIsFile], id: UInt64 = 0,
                   inode: UInt64? = nil) -> FileEvent {
    FileEvent(path: relative.isEmpty ? root : root + "/" + relative, flags: flags, id: id, inode: inode)
}

private func batch(caseSensitive: Bool = false, replaying: Bool = false) throws -> WatchBatch {
    WatchBatch(folderPath: root, rules: try IgnoreRules(IgnoreRules.defaultText, caseSensitive: caseSensitive),
               timing: timing, replaying: replaying)
}

@Suite("Collecting watcher events", .timeLimit(.minutes(5)))
struct WatchBatchTests {
    @Test("changes are recorded once no event came for the quiet time")
    func settles() throws {
        var batch = try batch()
        #expect(batch.deadline() == nil)
        batch.add([event("a.txt", id: 5)], at: at(0))
        #expect(batch.deadline() == at(1.5))
        batch.add([event("b.txt", id: 6)], at: at(1))
        #expect(batch.deadline() == at(2.5))
        let flush = batch.take()
        #expect(flush.paths == ["a.txt", "b.txt"] && flush.eventID == 6 && flush.fullRescan == nil)
        #expect(batch.isEmpty && batch.deadline() == nil)
    }

    @Test("a file written constantly is recorded at the latest after the maximum delay")
    func maximumDelay() throws {
        var batch = try batch()
        for tenth in 0..<200 { batch.add([event("app.log", id: UInt64(tenth + 1))], at: at(Double(tenth) / 10)) }
        #expect(batch.deadline() == at(10))
    }

    @Test("one event with every flag is one path; flags never say what happened", .safety("M11"))
    func coalescedFlags() throws {
        var batch = try batch()
        let all: FileEventFlags = [.itemCreated, .itemRemoved, .itemRenamed, .itemModified, .itemInodeMetaMod,
                                   .itemXattrMod, .itemIsFile]
        batch.add([event("src/a.swift", all, id: 3, inode: 9), event("src/a.swift", all, id: 4, inode: 9)], at: at(0))
        #expect(batch.take().paths == ["src/a.swift"])
    }

    @Test("the first half of a rename waits for its second half; a lone half waits the hold time")
    func renameHalves() throws {
        var batch = try batch()
        batch.add([event("old.txt", [.itemRenamed, .itemIsFile], id: 1, inode: 42)], at: at(0))
        // Quiet time alone would allow 1.5 s; the hold is shorter, so 1.5 s it is.
        #expect(batch.deadline() == at(1.5))
        var long = WatchBatch(folderPath: root, rules: try IgnoreRules("", caseSensitive: false),
                              timing: WatchTiming(quiet: .milliseconds(100), renameHold: .seconds(1)))
        long.add([event("old.txt", [.itemRenamed, .itemIsFile], id: 1, inode: 42)], at: at(0))
        #expect(long.deadline() == at(1))  // held for the second half
        long.add([event("new.txt", [.itemRenamed, .itemIsFile], id: 2, inode: 42)], at: at(0.3))
        #expect(long.deadline() == at(0.4))  // paired: only the quiet time is left
        #expect(long.take().paths == ["new.txt", "old.txt"])
    }

    @Test("rename halves delivered in separate callbacks end up in one flush")
    func renameAcrossCallbacks() throws {
        var batch = try batch()
        batch.add([event("dir", [.itemRenamed, .itemIsDir], id: 1, inode: 7)], at: at(0))
        batch.add([event("moved/dir", [.itemRenamed, .itemIsDir], id: 2, inode: 7)], at: at(0.05))
        #expect(batch.take().paths == ["dir", "moved/dir"])
    }

    @Test("dropped events, wrapped IDs and a rescan of the folder itself ask for a full rescan", .safety("M08"),
          arguments: [FileEventFlags.userDropped, .kernelDropped, .eventIDsWrapped])
    func fullRescanFlags(_ flag: FileEventFlags) throws {
        var batch = try batch()
        batch.add([event("a.txt", id: 1)], at: at(0))
        batch.add([event("", [flag], id: 2)], at: at(0.1))
        batch.add([event("b.txt", id: 3)], at: at(0.2))
        let flush = batch.take()
        #expect(flush.fullRescan != nil && flush.paths.isEmpty && flush.eventID == 3)
    }

    @Test("MustScanSubDirs on a subfolder captures that subtree only; on the folder itself, everything", .safety("M09"))
    func mustScanSubDirs() throws {
        var batch = try batch()
        batch.add([event("src", [.mustScanSubDirs], id: 1), event("README.md", id: 2)], at: at(0))
        let flush = batch.take()
        #expect(flush.paths == ["README.md", "src"] && flush.fullRescan == nil)
        batch.add([event("", [.mustScanSubDirs], id: 3)], at: at(1))
        #expect(batch.take().fullRescan != nil)
    }

    @Test("RootChanged asks to check the folder itself, then rescan it")
    func rootChanged() throws {
        var batch = try batch()
        batch.add([event("", [.rootChanged], id: 1)], at: at(0))
        let flush = batch.take()
        #expect(flush.rootChanged && flush.fullRescan != nil)
    }

    @Test("ignored paths and the folder itself are not captured")
    func ignoredAndRoot() throws {
        var batch = try batch()
        batch.add([event("node_modules/react/index.js"), event("node_modules", [.itemCreated, .itemIsDir]),
                   event("src/.DS_Store"), event("x.tmp"), event("", [.itemInodeMetaMod, .itemIsDir], id: 9),
                   event("src/main.swift")], at: at(0))
        let flush = batch.take()
        #expect(flush.paths == ["src/main.swift"])
        #expect(flush.eventID == 9)  // ignored events still move the saved ID forward
    }

    @Test("an event outside the folder means a full rescan, never a guess")
    func outsideFolder() throws {
        var batch = try batch()
        batch.add([FileEvent(path: "/Volumes/Work/project-other/a.txt", flags: .itemModified, id: 1)], at: at(0))
        #expect(batch.take().fullRescan != nil)
    }

    @Test("a trailing slash on the folder path changes nothing")
    func trailingSlash() throws {
        var batch = WatchBatch(folderPath: root + "/", rules: try IgnoreRules("", caseSensitive: false), timing: timing)
        batch.add([event("a.txt")], at: at(0))
        #expect(batch.take().paths == ["a.txt"])
    }

    @Test("two spellings of one path on a case-insensitive volume are one path")
    func spellings() throws {
        var insensitive = try batch()
        insensitive.add([event("README.md"), event("readme.md"), event("cafe\u{301}.txt"), event("caf\u{E9}.txt")], at: at(0))
        #expect(insensitive.take().paths.count == 2)
        var sensitive = try batch(caseSensitive: true)
        sensitive.add([event("README.md"), event("readme.md")], at: at(0))
        #expect(sensitive.take().paths.count == 2)
    }

    @Test("over 5,000 paths collapse to their top-level items; too many of those mean a full rescan", .safety("M07"))
    func bursts() async throws {
        // About two seconds of CPU on a CI runner: off the cooperative pool and through the gate, so
        // timed tests in this process (XPC deadlines) are not measured beside it.
        let empty = try batch()
        let (collapsed, tooMany, flood) = try await ExclusiveTestWork.run {
            try await offPool {
                var batch = empty
                batch.add((0..<6_000).map { event("src/gen/f\($0).txt") } + [event("docs/a.md")], at: at(0))
                let collapsed = batch.take()
                batch.add((0..<6_000).map { event("f\($0).txt") }, at: at(0))
                let tooMany = batch.take()
                batch.add((0..<50_001).map { _ in event("same.txt") }, at: at(0))
                return (collapsed, tooMany, batch.take())
            }
        }
        #expect(collapsed.paths == ["docs", "src"])
        #expect(tooMany.fullRescan != nil)
        #expect(flood.fullRescan != nil)
    }

    @Test("replayed events are marked until FSEvents says the history is done")
    func replay() throws {
        var batch = try batch(replaying: true)
        batch.add([event("a.txt", id: 10)], at: at(0))
        batch.add([event("", [.historyDone], id: 11)], at: at(0.1))
        let first = batch.take()
        #expect(first.replayed && first.eventID == 11)
        batch.add([event("b.txt", id: 12)], at: at(1))
        #expect(!batch.take().replayed)
    }

    @Test("a flush that could not be recorded is put back and merged with new events")
    func restore() throws {
        var batch = try batch()
        batch.add([event("a.txt", id: 5)], at: at(0))
        let failed = batch.take()
        batch.add([event("b.txt", id: 6)], at: at(1))
        batch.restore(failed, at: at(2))
        let flush = batch.take()
        #expect(flush.paths == ["a.txt", "b.txt"] && flush.eventID == 6)
    }
}

private let offPoolQueue = DispatchQueue(label: "UndoKitTests.offPool")

/// Runs CPU-heavy or file-reading test work on its own queue, never on Swift concurrency's
/// cooperative pool: a blocked pool thread delays every other test's resumption (a 200 ms XPC
/// deadline measured 0.79 s on a 3-core runner while the source scans ran on the pool).
func offPool<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        offPoolQueue.async { continuation.resume(with: Result { try work() }) }
    }
}
