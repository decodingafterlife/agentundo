import Darwin
import Foundation
import Testing
@testable import UndoKit
import UndoTestSupport

/// The test-only helper executable, built next to this test bundle.
func helperPath() throws -> String {
    var info = Dl_info()
    guard dladdr(#dsohandle, &info) != 0, let name = info.dli_fname else { throw POSIXError(.ENOENT) }
    var url = URL(fileURLWithPath: String(cString: name))
    while url.pathExtension != "xctest" && url.path != "/" { url.deleteLastPathComponent() }
    let helper = url.deletingLastPathComponent().appendingPathComponent("UndoKillTestHelper").path
    guard FileManager.default.isExecutableFile(atPath: helper) else { throw POSIXError(.ENOENT) }
    return helper
}

private struct HelperDidNotStop: Error, CustomStringConvertible {
    var output: String
    var description: String { "the helper did not reach its stop point; output:\n\(output)" }
}

private let processQueue = DispatchQueue(label: "SnapshotKillTests.process")

/// Starts the helper, waits until it prints STOPPED, then kills it with SIGKILL. With `whenReady`,
/// first waits for its line (such as WATCHING) and runs its action (changing files), then waits
/// for STOPPED. Runs on its own queue: waiting on a pipe must not block Swift concurrency's threads.
func runAndKill(_ arguments: [String],
                whenReady: (line: String, action: @Sendable () throws -> Void)? = nil) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        processQueue.async {
            continuation.resume(with: Result {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: try helperPath())
                process.arguments = arguments
                let output = Pipe()
                process.standardOutput = output
                try process.run()
                // A helper that never stops is killed after a minute, failing the test.
                let deadline = DispatchWorkItem { kill(process.processIdentifier, SIGKILL) }
                DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: deadline)
                var text = ""
                var ready = whenReady == nil
                var failure: (any Error)?
                while !text.contains("STOPPED\n") {
                    let chunk = output.fileHandleForReading.availableData
                    if chunk.isEmpty { break }
                    text += String(decoding: chunk, as: UTF8.self)
                    if !ready, let whenReady, text.contains(whenReady.line + "\n") {
                        ready = true
                        do { try whenReady.action() } catch {
                            failure = error
                            break
                        }
                    }
                }
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
                deadline.cancel()
                if let failure { throw failure }
                guard text.contains("STOPPED\n"), process.terminationReason == .uncaughtSignal,
                      process.terminationStatus == SIGKILL else { throw HelperDidNotStop(output: text) }
            })
        }
    }
}

@Suite("Snapshot store killed with SIGKILL", .temporaryAPFSVolume, .timeLimit(.minutes(5)))
struct SnapshotKillTests {
    @Test("an agent killed while copying or after publishing leaves no trace once restarted", .safety("M69"),
          arguments: ["copies:50", "published"])
    func killedMidSnapshot(_ point: String) async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try volume.makeScratchDirectory(named: "watched")
        try await offPool {
            for index in 0..<200 {
                let directory = watched.appendingPathComponent("d\(index % 10)")
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try Data("file \(index)".utf8).write(to: directory.appendingPathComponent("f\(index).txt"))
            }
        }

        try await runAndKill([locations.root.path, watched.path, point])

        let layout = StoreLayout(root: locations.storeRoot)
        let leftovers = try StoreFiles.namesBlocking(in: layout.root) ?? []
        #expect(leftovers.count == 1)  // the folder's directory, holding the unrecorded snapshot

        let startup = try await HistoryStartup.open(locations: locations, clock: SystemWallClock())
        let journal = startup.journal
        #expect(startup.store.removedIncompleteSnapshots.count == 1)
        #expect(startup.store.unrecognised.isEmpty)
        let folders = try await journal.folders()
        #expect(folders.count == 1)
        let folder = try #require(folders.first)
        #expect(try StoreFiles.namesBlocking(in: layout.folderDirectory(folder.uuid)) == [])
        #expect(try await journal.snapshot(at: Date(timeIntervalSince1970: 4_000_000_000), folder: folder.id) == nil)
        #expect(try await journal.pendingSnapshots().isEmpty)

        // The folder is watched without a baseline; taking it now works.
        let store = try await SnapshotStore.open(journal: journal, locations: locations)
        let result = try await store.baseline(folder: folder.id)
        #expect(result.copied == 200)
        for entry in try await journal.tree(folder: folder.id, at: try #require(result.snapshot).id) where entry.kind == .file {
            let stored = try #require(entry.storedPath)
            #expect(try hashOf(layout.path(of: stored)) == hashOf(watched.path + "/" + entry.relativePath))
        }
        try await journal.close()
    }
}
