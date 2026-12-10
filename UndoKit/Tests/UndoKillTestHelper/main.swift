// Test helper, never shipped: starts the engine on the given locations and watches a folder, then
// stops at a chosen point and waits there to be killed with SIGKILL by the test that started it.
//
// Usage: UndoKillTestHelper <engine data folder> <folder to watch> <point>
//   copies:<n>        stop after copying n items of the baseline
//   published         stop after the baseline's directory is published, before it is recorded
//   heartbeat         start a run, write a heartbeat, stop (no folder is watched)
//   capture:<prefix>  watch the folder with FSEvents and print "WATCHING"; stop just before
//                     capturing a batch that holds a path starting with <prefix>
// Prints "STOPPED" (and flushes) when it reaches the point; "DONE" if it never did.
import Darwin
import Foundation
import UndoKit

let arguments = CommandLine.arguments
guard arguments.count == 4 else {
    FileHandle.standardError.write(Data("usage: UndoKillTestHelper <data> <folder> <point>\n".utf8))
    exit(64)
}

/// Says where it stopped, then never returns: the test kills the process here.
@Sendable func stopHere() -> Never {
    FileHandle.standardOutput.write(Data("STOPPED\n".utf8))
    while true { pause() }
}

let point = arguments[3]
let locations = EngineLocations(root: URL(fileURLWithPath: arguments[1], isDirectory: true))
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
_ = try await store.watch(arguments[2])
FileHandle.standardOutput.write(Data("DONE\n".utf8))
