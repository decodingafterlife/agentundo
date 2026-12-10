// Test helper, never shipped: starts the engine on the given locations and watches a folder, then
// stops at a chosen point and waits there to be killed with SIGKILL by the test that started it.
//
// Usage: UndoKillTestHelper <engine data folder> <folder to watch> (copies:<n> | published)
// Prints "STOPPED" (and flushes) when it reaches the point; "DONE" if it never did.
import Darwin
import Foundation
import UndoKit

let arguments = CommandLine.arguments
guard arguments.count == 4 else {
    FileHandle.standardError.write(Data("usage: UndoKillTestHelper <data> <folder> (copies:<n> | published)\n".utf8))
    exit(64)
}

/// Says where it stopped, then never returns: the test kills the process here.
@Sendable func stopHere() -> Never {
    FileHandle.standardOutput.write(Data("STOPPED\n".utf8))
    while true { pause() }
}

let point = arguments[3]
var hooks = StoreTestHooks()
if point.hasPrefix("copies:"), let count = Int(point.dropFirst("copies:".count)) {
    hooks.afterCopy = { copied in if copied == count { stopHere() } }
} else if point == "published" {
    hooks.afterPublish = { stopHere() }
} else {
    FileHandle.standardError.write(Data("unknown stop point \(point)\n".utf8))
    exit(64)
}

let locations = EngineLocations(root: URL(fileURLWithPath: arguments[1], isDirectory: true))
let startup = try await HistoryStartup.open(locations: locations, clock: SystemWallClock())
let store = try await SnapshotStore.open(journal: startup.journal, locations: locations, hooks: hooks)
_ = try await store.watch(arguments[2])
FileHandle.standardOutput.write(Data("DONE\n".utf8))
