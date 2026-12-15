import Darwin
import Foundation
import GRDB
import Testing
@testable import UndoKit
import UndoTestSupport

// Kills at every durable step. The helper (`steps:<n>:<phase>`) runs one phase on prepared data and
// kills itself with SIGKILL right after its n-th durable step (`DurableSteps`: each item copied, a
// publish, each commit, each change a restore makes, each copy cleanup deletes), so the point is
// exact and needs no race. One run with n = 0 counts the steps S. On push, steps 1 and S and three
// seeded ones are killed, plus one kill at a random time; nightly, every step and ten random times.
// Replay one step with UNDO_KILL_STEP=<n>. A random time is a fraction of the phase's unkilled run,
// printed with each; replay one with UNDO_KILL_AT=<phase>:<fraction> (that phase only, no step
// kills). Timing differs between runs and machines, so a replay lands near the same point, not on
// the same instruction.
//
// After each kill the test starts the history as the agent does and audits it: nothing
// unrecognised, pending or half-made; every recorded snapshot exactly the folder as it was when it
// was taken (from the store's copies: contents, mode, flags, dates, extended attributes); every
// referenced copy present; the integrity check; a rescan equal to the disk. For a restore, no path
// present both before and at its target is ever missing, and no temporary item stays.

enum KillPhase: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case baseline, capture, restore, cleanup
    var testDescription: String { rawValue }
}

private let day: TimeInterval = 86_400
private let helperQueue = DispatchQueue(label: "KillStepTests.helper")

private struct HelperRun {
    var output: String
    var killed: Bool
    var seconds: Double

    var steps: Int? {
        output.split(separator: "\n").first { $0.hasPrefix("STEPS ") }.flatMap { Int($0.dropFirst(6)) }
    }
}

/// Runs the helper to the end, or until it kills itself, or until `killAfter` seconds (SIGKILL from
/// here). A helper still running after a minute is killed and reported. Off the concurrency pool.
private func runHelper(_ arguments: [String], killAfter: Double? = nil) async throws -> HelperRun {
    try await withCheckedThrowingContinuation { continuation in
        helperQueue.async {
            continuation.resume(with: Result {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: try helperPath())
                process.arguments = arguments
                let output = Pipe(), errors = Pipe()
                process.standardOutput = output
                process.standardError = errors
                let start = DispatchTime.now()
                try process.run()
                let pid = process.processIdentifier
                let timeout = DispatchWorkItem { kill(pid, SIGKILL) }
                DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: timeout)
                let early = killAfter.map { delay in
                    let item = DispatchWorkItem { kill(pid, SIGKILL) }
                    DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: item)
                    return item
                }
                let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                let problems = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
                timeout.cancel()
                early?.cancel()
                let seconds = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
                let killed = process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL
                guard killed || (process.terminationStatus == 0 && text.contains("DONE\n")) else {
                    throw ScenarioFailure("the helper failed (\(process.terminationStatus)): \(text)\(problems)")
                }
                if killed, killAfter == nil, seconds > 50 { throw ScenarioFailure("the helper hung: \(text)\(problems)") }
                return HelperRun(output: text, killed: killed, seconds: seconds)
            })
        }
    }
}

private func write(_ path: String, _ text: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

private func setAttribute(_ path: String, _ name: String, _ value: String) throws {
    guard setxattr(path, name, value, value.utf8.count, 0, XATTR_NOFOLLOW) == 0 else {
        throw ScenarioFailure("setxattr \(path): \(String(cString: strerror(errno)))")
    }
}

/// The folder before: three folders of files (one folder and one file with an extended attribute),
/// a symlink and an empty folder.
private func makeTree(_ root: String) throws {
    for folder in 0..<3 {
        try FileManager.default.createDirectory(atPath: "\(root)/d\(folder)", withIntermediateDirectories: false)
        for file in 0..<6 {
            try write("\(root)/d\(folder)/f\(file).txt", String(repeating: "\(folder)\(file)", count: 1 + file * 400))
        }
    }
    try setAttribute("\(root)/d1", "com.example.colour", "blue")
    try setAttribute("\(root)/d0/f0.txt", "com.example.tag", "one")
    try FileManager.default.createDirectory(atPath: "\(root)/empty", withIntermediateDirectories: false)
    guard symlink("d0/f0.txt", "\(root)/link") == 0 else { throw ScenarioFailure("symlink") }
}

/// The changes a capture records and a restore undoes: edits, a deletion, a rename, new files and a
/// new folder with an attribute, a mode change, a file turned into a folder, an attribute changed.
private func change(_ root: String) throws {
    try write("\(root)/d0/f1.txt", "edited")
    guard unlink("\(root)/d1/f2.txt") == 0, rename("\(root)/d1/f3.txt", "\(root)/d1/g3.txt") == 0,
          chmod("\(root)/d0/f4.txt", 0o600) == 0, unlink("\(root)/d2/f5.txt") == 0 else {
        throw ScenarioFailure("change: \(String(cString: strerror(errno)))")
    }
    try FileManager.default.createDirectory(atPath: "\(root)/d2/f5.txt", withIntermediateDirectories: false)
    try write("\(root)/d2/f5.txt/inside.txt", "now a folder")
    for index in 0..<3 { try write("\(root)/d2/new\(index).txt", "new \(index)") }
    try FileManager.default.createDirectory(atPath: "\(root)/added", withIntermediateDirectories: false)
    try setAttribute("\(root)/added", "com.example.colour", "red")
    try write("\(root)/added/a.txt", "a")
    try setAttribute("\(root)/d1", "com.example.colour", "green")
}

/// One prepared case: its own data folder and watched folder, what each kind of snapshot must hold,
/// and the helper's arguments.
private struct KillCase {
    let locations: EngineLocations
    let watched: String
    let clock: TestWallClock
    let point: (Int) -> String
    /// What a snapshot with this trigger must hold, if it is recorded. Nil: it may be there, but
    /// cleanup pruned some of its versions, so it is not the whole folder any more.
    let oracles: [SnapshotTrigger: TreeDigest?]
    /// Paths present both before a restore and at its target: never missing.
    let mustStay: [String]

    var layout: StoreLayout { StoreLayout(root: locations.storeRoot) }

    static func make(_ phase: KillPhase) async throws -> KillCase {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try realPath(try volume.makeScratchDirectory(named: "watched").path)
        let clock = TestWallClock()
        try await offPool { try makeTree(watched) }
        let before = try await offPool { try TreeDigest.of(watched) }
        guard phase != .baseline else {
            return KillCase(locations: locations, watched: watched, clock: clock,
                            point: { "steps:\($0):baseline" }, oracles: [.baseline: before], mustStay: [])
        }
        let journal = try await HistoryStartup.open(locations: locations, clock: clock).journal
        let store = try await SnapshotStore.open(journal: journal, locations: locations)
        let (folder, baseline) = try await store.watch(watched)
        clock.advance(by: day)
        try await offPool { try change(watched) }
        let after = try await offPool { try TreeDigest.of(watched) }
        if phase != .capture { _ = try await store.rescan(folder: folder.id, eventID: nil, deviceUUID: nil) }
        try await journal.close()
        switch phase {
        case .baseline:
            preconditionFailure("handled above")
        case .capture:
            return KillCase(locations: locations, watched: watched, clock: clock, point: { "steps:\($0):capture" },
                            oracles: [.baseline: before, .rescan: after], mustStay: [])
        case .restore:
            let target = try #require(baseline.snapshot).id
            let stay = Set(before.items.keys).intersection(after.items.keys).sorted()
            return KillCase(locations: locations, watched: watched, clock: clock,
                            point: { "steps:\($0):restore:\(target)" },
                            oracles: [.baseline: before, .rescan: after, .beforeRestore: after, .restore: before],
                            mustStay: stay)
        case .cleanup:
            // 40 days on, the Pro window (30) prunes every version replaced a day after the baseline.
            clock.advance(by: 40 * day)
            let time = clock.now().timeIntervalSince1970
            return KillCase(locations: locations, watched: watched, clock: clock, point: { "steps:\($0):cleanup:\(time)" },
                            oracles: [.baseline: nil, .rescan: after], mustStay: [])
        }
    }

    /// The folder as a recorded snapshot holds it, read from the store's copies.
    func recorded(_ journal: Journal, folder: FolderID, at snapshot: SnapshotID) async throws -> TreeDigest {
        let entries = try await journal.tree(folder: folder, at: snapshot)
        let layout = layout
        return try await offPool {
            var items: [String: TreeDigest.Item] = [:]
            for entry in entries {
                guard let stored = entry.storedPath else {
                    throw ScenarioFailure("\(entry.relativePath) has no copy (\(String(describing: entry.issue)))")
                }
                items[TreeDigest.key(entry.relativePath)] = try TreeDigest.item(at: layout.path(of: stored))
            }
            return TreeDigest(items: items)
        }
    }

    /// Paths of `mustStay` missing from the folder now.
    func missing() async throws -> [String] {
        let watched = watched, keys = mustStay
        let present = try await offPool { try TreeDigest.of(watched) }
        return keys.filter { present.items[$0] == nil }
    }

    /// Starts as the agent does after the kill and checks everything (see the file's comment).
    func audit(_ what: String) async throws {
        let missingAfterKill = try await missing()
        #expect(missingAfterKill.isEmpty, "\(what): missing after the kill: \(missingAfterKill)")

        let startup = try await HistoryStartup.open(locations: locations, clock: clock)
        let journal = startup.journal
        #expect(startup.store.unrecognised.isEmpty, "\(what): unrecognised \(startup.store.unrecognised)")
        let store = try await SnapshotStore.open(journal: journal, locations: locations)
        guard let folder = try await journal.folders().first else {
            // Killed before the folder was added: nothing may be left.
            #expect(try await journal.allSnapshots().isEmpty, "\(what)")
            try await journal.close()
            return
        }
        for snapshot in try await journal.allSnapshots() {
            guard let oracle = oracles[snapshot.trigger] else {
                Issue.record("\(what): unexpected \(snapshot.trigger) snapshot \(snapshot.id)")
                continue
            }
            guard let expected = oracle else { continue }
            let differences = try await recorded(journal, folder: folder.id, at: snapshot.id).differences(from: expected)
            #expect(differences.isEmpty, "\(what): \(snapshot.trigger) snapshot \(snapshot.id):\n\(differences.joined(separator: "\n"))")
        }

        _ = try await store.finishInterruptedRestores()
        _ = try await journal.completePendingDeletions(layout)
        #expect(try await missing().isEmpty, "\(what): missing after the restart")
        #expect(try await journal.pendingSnapshots().isEmpty, "\(what): pending snapshots")
        #expect(try await journal.pendingDeletions().isEmpty, "\(what): pending deletions")
        #expect(try await journal.pendingRestores().isEmpty, "\(what): pending restores")
        let check = try await journal.checkCopies(layout)
        #expect(check.missing.isEmpty && check.damaged.isEmpty, "\(what): \(check)")
        let integrity = try await journal.withReader { try String.fetchAll($0, sql: "PRAGMA integrity_check") }
        #expect(integrity == ["ok"], "\(what): \(integrity)")
        let root = layout.root, watched = watched
        let (partial, temporary) = try await offPool {
            (try FileManager.default.subpathsOfDirectory(atPath: root).filter { $0.hasSuffix(".partial") },
             try FileManager.default.subpathsOfDirectory(atPath: watched).filter {
                 ($0 as NSString).lastPathComponent.hasPrefix(".agentundo-restore-") })
        }
        #expect(partial.isEmpty, "\(what): left in the store: \(partial)")
        #expect(temporary.isEmpty, "\(what): temporary items left: \(temporary)")

        if try await journal.hasSnapshots(folder: folder.id) {
            _ = try await store.rescan(folder: folder.id, eventID: nil, deviceUUID: nil)
        } else {
            _ = try await store.baseline(folder: folder.id)
        }
        try await expectHistoryMatchesDisk(journal: journal, folder: folder.id, watched: watched, layout: layout)
        try await journal.close()
    }
}

/// The random kill time in UNDO_KILL_AT (`<phase>:<fraction>`), if set.
private func killTimeReplay() throws -> (phase: KillPhase, fraction: Double)? {
    guard let text = ProcessInfo.processInfo.environment["UNDO_KILL_AT"], !text.isEmpty else { return nil }
    let parts = text.split(separator: ":", maxSplits: 1).map(String.init)
    guard parts.count == 2, let phase = KillPhase.allCases.first(where: { "\($0)" == parts[0] }),
          let fraction = Double(parts[1]), (0...1).contains(fraction) else {
        throw ScenarioFailure("UNDO_KILL_AT=\(text) is not <phase>:<fraction 0...1> (phases: \(KillPhase.allCases.map { "\($0)" }))")
    }
    return (phase, fraction)
}

/// The steps killed: steps 1 and `count` and three seeded ones on push, every step nightly, or the
/// one in UNDO_KILL_STEP.
private func chosenSteps(count: Int, phase: KillPhase, level: SafetyLevel) throws -> [Int] {
    if let text = ProcessInfo.processInfo.environment["UNDO_KILL_STEP"], !text.isEmpty {
        guard let step = Int(text), step >= 1 else { throw ScenarioFailure("UNDO_KILL_STEP=\(text) is not a step") }
        return [step]
    }
    guard level == .push, count > 5 else { return Array(1...max(count, 1)) }
    var random = SeededGenerator(seed: 0x4B11_0000 + UInt64(KillPhase.allCases.firstIndex(of: phase)!))
    var steps: Set<Int> = [1, count]
    while steps.count < 5 { steps.insert(random.int(in: 2...(count - 1))) }
    return steps.sorted()
}

@Suite("Killed at every durable step", .temporaryAPFSVolume(sizeMegabytes: 400), .timeLimit(.minutes(5)))
struct KillStepTests {
    @Test("killed with SIGKILL at a durable step of a baseline, capture, restore or cleanup, or at a random time: the next start leaves nothing half-made, every snapshot is exactly the folder when it was taken, every copy is there, and a restore never loses a path present before and at its target",
          .safety("M85", "M69", "M49", "M28", "R1", "R2"), arguments: KillPhase.allCases)
    func killed(phase: KillPhase) async throws {
        let level = try SafetyLevel.current()
        let replay = try killTimeReplay()
        if let replay, replay.phase != phase { return }
        let counting = try await KillCase.make(phase)
        let run = try await runHelper([counting.locations.root.path, counting.watched, counting.point(0)])
        let count = try #require(run.steps, "no step count: \(run.output)")
        try await counting.audit("\(phase), not killed")
        let steps = replay == nil ? try chosenSteps(count: count, phase: phase, level: level) : []
        print("kill steps, \(phase): \(count) steps; killing at \(steps) (replay: UNDO_KILL_STEP=<n>)")

        for step in steps {
            let kase = try await KillCase.make(phase)
            let killed = try await runHelper([kase.locations.root.path, kase.watched, kase.point(step)])
            #expect(killed.killed, "\(phase) step \(step): the helper finished without reaching it")
            try await kase.audit("\(phase) step \(step)")
        }

        // At random times: between steps too, wherever the process happens to be.
        var random = SeededGenerator(seed: 0x7173_0000 + UInt64(KillPhase.allCases.firstIndex(of: phase)!)
                                     + (level == .push ? 0 : UInt64(Date().timeIntervalSince1970 / day) << 8))
        let fractions = replay.map { [$0.fraction] }
            ?? (0..<level.pick(push: 1, nightly: 10)).map { _ in Double(random.int(in: 0...1_000)) / 1_000 }
        print("kill times, \(phase): \(fractions.map { String(format: "%.3f", $0) }) of a \(String(format: "%.3f", run.seconds)) s run (replay: UNDO_KILL_AT=\(phase):<fraction>)")
        for fraction in fractions {
            let delay = fraction * run.seconds
            let kase = try await KillCase.make(phase)
            _ = try await runHelper([kase.locations.root.path, kase.watched, kase.point(0)], killAfter: delay)
            try await kase.audit("\(phase) killed at \(String(format: "%.3f", fraction)) of the run (\(String(format: "%.3f", delay)) s); replay: UNDO_KILL_AT=\(phase):\(String(format: "%.3f", fraction))")
        }
    }

    /// Every push: the history is created in its first steps (`NewHistory`). Kills there once left
    /// a file every later start refused: a table without our application id, or a hot journal.
    @Test("killed at each of the first steps of the agent's first start, while its history is created: the next start opens and completes it",
          .safety("M84", "M85"))
    func killedWhileCreatingTheHistory() async throws {
        let counting = try await KillCase.make(.baseline)
        let run = try await runHelper([counting.locations.root.path, counting.watched, counting.point(0)])
        let inPlace = run.output.split(separator: "\n").first { $0.hasPrefix("IN-PLACE ") }.flatMap { Int($0.dropFirst(9)) }
        #expect(inPlace != nil, "the new history was not put in place whole: \(run.output)")
        // Every step of the creation, the one that puts it in place, and the next.
        for step in 1...((inPlace ?? 5) + 1) {
            let kase = try await KillCase.make(.baseline)
            let killed = try await runHelper([kase.locations.root.path, kase.watched, kase.point(step)])
            #expect(killed.killed, "step \(step): the helper finished without reaching it")
            try await kase.audit("first start, step \(step)")
        }
    }

    @Test("killed in the middle of a write, with uncommitted pages in the WAL: the read-only startup check opens it, and nothing uncommitted is kept",
          .safety("M84", "M85"))
    func killedMidWrite() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try volume.makeScratchDirectory(named: "watched").path
        try await runAndKill([locations.root.path, watched, "midwrite"])
        let database = locations.databaseURL.path
        var info = stat()
        #expect(lstat(database + "-wal", &info) == 0 && info.st_size > 0, "no WAL with pages")
        #expect(lstat(database + "-shm", &info) == 0, "no -shm")
        #expect(Journal.checkPath(locations.databaseURL) == database)  // the plain read-only check

        let startup = try await HistoryStartup.open(locations: locations, clock: SystemWallClock())
        let (alerts, integrity) = try await startup.journal.withReader { db in
            (try Int.fetchOne(db, sql: "SELECT count(*) FROM alerts WHERE kind = 'test'") ?? -1,
             try String.fetchAll(db, sql: "PRAGMA integrity_check"))
        }
        #expect(alerts == 0)
        #expect(integrity == ["ok"])
        try await startup.journal.close()
    }
}
