// Test helper, never shipped: starts the engine on the given locations and watches a folder, then
// stops at a chosen point and waits there to be killed with SIGKILL by the test that started it.
//
// Usage: UndoKillTestHelper <engine data folder> <folder to watch> <point>
//   copies:<n>        stop after copying n items of the baseline
//   published         stop after the baseline's directory is published, before it is recorded
//   heartbeat         start a run, write a heartbeat, stop (no folder is watched)
//   capture:<prefix>  watch the folder with FSEvents and print "WATCHING"; stop just before
//                     capturing a batch that holds a path starting with <prefix>
//   restore:<snapshot id>:<stop>
//                     restore the (already watched) folder to the snapshot, every deletion allowed,
//                     and stop at <stop>: before-snapshot (once the current state is saved),
//                     step-<k> (after the k-th change to the folder), before-record (after every
//                     change, before the result is recorded)
//   cleanup:<seconds since 1970>
//                     with the clock at that time, run cleanup (Pro window) on the existing history
//                     and stop once it is pruned, before any copy is deleted
//   engine            run the agent's engine (real FSEvents), watching the folder; print "RUNNING".
//                     On SIGTERM, stop as the agent does and exit 0 after printing "STOPPED-CLEAN"
//   policy            apply the agent's process-wide I/O policy and print "POLICY OFF" if it holds
//   steps:<n>:<phase>[:<argument>]
//                     open the history as the agent does and run one phase on the existing data:
//                     baseline (watch the folder), capture (rescan the watched folder), restore:<id>
//                     (restore it to that snapshot, every deletion allowed), cleanup:<seconds since
//                     1970> (with the clock then, Pro window). Kills itself with SIGKILL right after
//                     its n-th durable step (`DurableSteps`); with n = 0 it counts them and prints
//                     "STEPS <count>" (and "IN-PLACE <k>" if step k put a new history in place)
//                     before "DONE".
//   midwrite          open the history (creating it), then write inside one transaction until
//                     uncommitted pages are in its WAL, and stop there
// Prints "STOPPED" (and flushes) when it reaches the point; "DONE" if it never did.
import Darwin
import Foundation
import GRDB
import os
import UndoKit

let arguments = CommandLine.arguments
guard arguments.count == 4 else {
    FileHandle.standardError.write(Data("usage: UndoKillTestHelper <data> <folder> <point>\n".utf8))
    exit(64)
}

/// A clock stopped at a given time, for cleanup with old history.
struct FixedClock: WallClock {
    let date: Date
    func now() -> Date { date }
}

/// Says where it stopped, then never returns: the test kills the process here.
@Sendable func stopHere() -> Never {
    FileHandle.standardOutput.write(Data("STOPPED\n".utf8))
    while true { pause() }
}

let point = arguments[3]
let locations = EngineLocations(root: URL(fileURLWithPath: arguments[1], isDirectory: true))

if point.hasPrefix("steps:") {
    let parts = point.split(separator: ":", maxSplits: 3).map(String.init)
    guard parts.count >= 3, let target = Int(parts[1]), target >= 0 else { exit(64) }
    let phase = parts[2], argument = parts.count > 3 ? parts[3] : ""
    let counter = OSAllocatedUnfairLock(initialState: (count: 0, inPlace: 0))
    DurableSteps.install { name in
        let step = counter.withLock { state in
            state.count += 1
            if name == "history-in-place" { state.inPlace = state.count }
            return state.count
        }
        if step == target { kill(getpid(), SIGKILL) }
    }
    let clock: any WallClock
    if phase == "cleanup" {
        guard let seconds = Double(argument) else { exit(64) }
        clock = FixedClock(date: Date(timeIntervalSince1970: seconds))
    } else {
        clock = SystemWallClock()
    }
    let startup = try await HistoryStartup.open(locations: locations, clock: clock)
    let store = try await SnapshotStore.open(journal: startup.journal, locations: locations)
    switch phase {
    case "baseline":
        _ = try await store.watch(arguments[2])
    case "capture":
        guard let folder = try await startup.journal.folders().first else { exit(65) }
        _ = try await store.rescan(folder: folder.id, eventID: nil, deviceUUID: nil)
    case "restore":
        guard let snapshot = Int64(argument), let folder = try await startup.journal.folders().first else { exit(65) }
        let plan = try await store.planRestore(folder: folder.id, scope: .folder, at: .snapshot(snapshot), tier: .pro)
        _ = try await store.restore(plan, confirmation: RestoreConfirmation(
            planHash: plan.hash, allowDeletes: true, unlockLocked: false, initiator: .cliNoTerminal), tier: .pro)
    case "cleanup":
        _ = try await store.cleanup(license: .confirmed(.pro))
    default:
        FileHandle.standardError.write(Data("unknown phase \(phase)\n".utf8))
        exit(64)
    }
    try await startup.journal.close()
    let (count, inPlace) = counter.withLock { ($0.count, $0.inPlace) }
    FileHandle.standardOutput.write(Data("STEPS \(count)\n\(inPlace > 0 ? "IN-PLACE \(inPlace)\n" : "")DONE\n".utf8))
    exit(0)
}
if point == "midwrite" {
    let startup = try await HistoryStartup.open(locations: locations, clock: SystemWallClock())
    try await startup.journal.close()
    // A raw connection with a one-page cache: a transaction larger than that spills its pages into
    // the WAL before it commits.
    let pool = try DatabasePool(path: locations.databaseURL.path)
    try pool.writeWithoutTransaction { try $0.execute(sql: "PRAGMA cache_size = 1") }
    try pool.write { db in
        for index in 0..<2_000 {
            try db.execute(sql: "INSERT INTO alerts (kind, created_at, detail) VALUES ('test', ?, ?)",
                           arguments: [index, String(repeating: "x", count: 2_000)])
        }
        stopHere()
    }
}
if point == "policy" {
    try ProcessPolicy.disableDatalessMaterialization()
    FileHandle.standardOutput.write(Data((ProcessPolicy.datalessMaterializationIsOff() ? "POLICY OFF\n" : "POLICY ON\n").utf8))
    exit(0)
}
if point == "engine" {
    // UNDO_TEST_FSEVENTS_LATENCY: the FSEvents latency, for measurements that compare latencies.
    let latency = ProcessInfo.processInfo.environment["UNDO_TEST_FSEVENTS_LATENCY"].flatMap(Double.init)
    let engine = AgentEngine(configuration: .init(locations: locations,
                                                  eventSource: latency.map { FSEventsSource(latency: $0) } ?? FSEventsSource()))
    // As in the agent: SIGTERM is handled by a dispatch source, never by the default action. On the
    // main queue: closures in top-level code are main-actor isolated, and Swift checks it.
    signal(SIGTERM, SIG_IGN)
    let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    termination.setEventHandler {
        Task {
            await engine.stop()
            FileHandle.standardOutput.write(Data("STOPPED-CLEAN\n".utf8))
            exit(0)
        }
    }
    termination.resume()
    await engine.start()
    // Several folders may be given, separated by "|".
    for path in arguments[2].split(separator: "|").map(String.init) {
        if case .failure(let error) = await engine.handle(.watch(path: path, requestID: nil)), error != .refused("\(path) is already watched") {
            FileHandle.standardError.write(Data("watch failed: \(error)\n".utf8))
        }
    }
    FileHandle.standardOutput.write(Data("RUNNING\n".utf8))
    while true { try await Task.sleep(for: .seconds(3_600)) }
}
var hooks = StoreTestHooks()
var watcherHooks = WatcherTestHooks()
if point.hasPrefix("copies:"), let count = Int(point.dropFirst("copies:".count)) {
    hooks.afterCopy = { copied in if copied == count { stopHere() } }
} else if point == "published" {
    hooks.afterPublish = { stopHere() }
} else if point == "heartbeat" {
    let journal = try await HistoryStartup.open(locations: locations, clock: SystemWallClock()).journal
    try await journal.beginRun()
    try await journal.heartbeat()
    stopHere()
} else if point.hasPrefix("restore:") {
    let parts = point.split(separator: ":")
    let stop = parts.count == 3 ? String(parts[2]) : ""
    if stop == "before-snapshot" {
        hooks.afterBeforeSnapshot = { stopHere() }
    } else if stop == "before-record" {
        hooks.beforeRestoreRecord = { stopHere() }
    } else if stop.hasPrefix("step-"), let count = Int(stop.dropFirst("step-".count)) {
        hooks.afterRestoreStep = { steps in if steps == count { stopHere() } }
    } else {
        FileHandle.standardError.write(Data("unknown restore stop \(stop)\n".utf8))
        exit(64)
    }
} else if point.hasPrefix("cleanup:") {
    guard let seconds = Double(point.dropFirst("cleanup:".count)) else { exit(64) }
    hooks.afterPrune = { stopHere() }
    let clock = FixedClock(date: Date(timeIntervalSince1970: seconds))
    let startup = try await HistoryStartup.open(locations: locations, clock: clock)
    let store = try await SnapshotStore.open(journal: startup.journal, locations: locations, hooks: hooks)
    _ = try await store.cleanup(license: .confirmed(.pro))
    FileHandle.standardOutput.write(Data("DONE\n".utf8))
    exit(0)
} else if point.hasPrefix("capture:") {
    let prefix = String(point.dropFirst("capture:".count))
    watcherHooks.beforeCapture = { paths in if paths.contains(where: { $0.hasPrefix(prefix) }) { stopHere() } }
} else {
    FileHandle.standardError.write(Data("unknown stop point \(point)\n".utf8))
    exit(64)
}

let startup = try await HistoryStartup.open(locations: locations, clock: SystemWallClock())
let store = try await SnapshotStore.open(journal: startup.journal, locations: locations, hooks: hooks)
if point.hasPrefix("capture:") {
    try await startup.journal.beginRun()
    try await startup.journal.heartbeat()
    let watcher = Watcher(store: store, source: FSEventsSource(), timing: WatchTiming(quiet: .milliseconds(200)),
                          hooks: watcherHooks)
    _ = try await watcher.watch(arguments[2])
    FileHandle.standardOutput.write(Data("WATCHING\n".utf8))
    while true { try await Task.sleep(for: .seconds(3_600)) }
}
if point.hasPrefix("restore:") {
    guard let snapshot = Int64(point.split(separator: ":")[1]),
          let folder = try await startup.journal.folders().first else { exit(65) }
    let plan = try await store.planRestore(folder: folder.id, scope: .folder, at: .snapshot(snapshot), tier: .pro)
    _ = try await store.restore(plan, confirmation: RestoreConfirmation(
        planHash: plan.hash, allowDeletes: true, unlockLocked: false, initiator: .cliNoTerminal), tier: .pro)
    FileHandle.standardOutput.write(Data("DONE\n".utf8))
    exit(0)
}
_ = try await store.watch(arguments[2])
FileHandle.standardOutput.write(Data("DONE\n".utf8))
