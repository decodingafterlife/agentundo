import Darwin
import Foundation
import Testing
import UndoIPC
@testable import UndoKit
import UndoTestSupport

/// One watched folder on the current test volume under the real engine with real FSEvents, driven
/// the way the CLI drives the agent: watch, checkpoint, preview and confirm a restore, undo. Each
/// checkpoint keeps a digest of the folder taken at that moment, so a restore to it can be compared
/// with what the folder really was.
final class ScenarioEngine: Sendable {
    struct Point: Sendable {
        var snapshot: SnapshotInfo
        var digest: TreeDigest
        /// Paths an accepted approximate checkpoint shows at an older version (see `checkpoint`).
        var approximatePaths: [String] = []
        /// An accepted approximate checkpoint that lists no paths: changes whose events had not
        /// come may be missing anywhere, so restores to it are not compared with its digest.
        var approximateEverywhere = false
    }

    let volume: TemporaryAPFSVolume
    let locations: EngineLocations
    /// The watched folder, as the engine stores it (symlinks resolved).
    let folder: String
    let engine: AgentEngine
    let options: TreeDigest.Options

    /// Starts the engine on a fresh data folder and creates the (still unwatched) folder `name`.
    /// `options` decide what the digests compare; ignored paths are usually excluded.
    init(named name: String, options: TreeDigest.Options = TreeDigest.Options(),
         configure: (inout AgentEngine.Configuration) -> Void = { _ in }) async throws {
        volume = try TemporaryAPFSVolume.requireCurrent()
        locations = try volume.makeEngineLocations()
        folder = try realPath(try volume.makeScratchDirectory(named: name).path)
        self.options = options
        var configuration = engineConfiguration(locations)
        configure(&configuration)
        engine = AgentEngine(configuration: configuration)
        await engine.start()
    }

    func path(_ relative: String) -> String { folder + "/" + relative }

    @discardableResult
    func watch() async throws -> WatchResultInfo {
        guard case .watched(let result) = try await engine.expect(.watch(path: folder, requestID: nil)) else {
            throw ScenarioFailure("watch did not answer with the watched folder")
        }
        return result
    }

    /// A checkpoint that includes every change made before it (it waits for the folder's flush
    /// marker), with a digest of the folder as it is now.
    ///
    /// With `acceptMarkerTimeout`, a checkpoint that is approximate only because a flush marker did
    /// not come in time (a loaded runner) is accepted: its paths are returned, and restores to it
    /// are compared with the digest everywhere else. A checkpoint whose listed paths were all held
    /// back only because their capture was still running at its 2 s deadline (`not_recorded_in_time`,
    /// a slow runner) is always accepted the same way: that is the designed behaviour, and the
    /// restore and undo checks stay exact outside those paths. Any other reason fails the test,
    /// with the reasons printed.
    func checkpoint(_ label: String, acceptMarkerTimeout: Bool = false) async throws -> Point {
        let digest = try await self.digest()
        guard case .checkpoint(let snapshot) = try await engine.expect(
            .checkpoint(path: folder, label: label, sessionID: nil, agent: nil)) else {
            throw ScenarioFailure("checkpoint did not answer with a snapshot")
        }
        var point = Point(snapshot: snapshot, digest: digest)
        guard snapshot.approximate else { return point }
        let paths = snapshot.approximatePaths ?? []
        let reasons = snapshot.approximateReasons ?? [:]
        let described = paths.map { "\($0): \((reasons[$0] ?? []).map(\.rawValue).joined(separator: ", "))" }
        let onlyMarkerTimeout = paths.isEmpty ? snapshot.approximateReason == .markerTimeout
                                              : paths.allSatisfy { reasons[$0] == [.markerTimeout] }
        let shown = paths.isEmpty ? "(no paths) \(snapshot.approximateReason?.rawValue ?? "no reason")"
                                  : described.joined(separator: "; ")
        let onlyLate = !paths.isEmpty && paths.allSatisfy { reasons[$0] == [.notRecordedInTime] }
        if (acceptMarkerTimeout && onlyMarkerTimeout) || onlyLate {
            print("checkpoint \(label) is approximate (\(onlyLate ? "capture past the deadline" : "a marker came late")), accepted: \(shown)")
            point.approximatePaths = paths
            point.approximateEverywhere = paths.isEmpty
        } else {
            Issue.record("checkpoint \(label) is approximate: \(shown)")
        }
        // Nothing may change between the digest and the checkpoint: the test does nothing meanwhile.
        return point
    }

    func digest() async throws -> TreeDigest {
        let folder = folder, options = options
        return try await offPool { try TreeDigest.of(folder, options: options) }
    }

    /// Previews and confirms a restore of `paths` (default: the whole folder), deletions allowed.
    func restore(to target: RestoreTarget, paths: [String]? = nil, unlock: Bool = false) async throws -> RestoreResultInfo {
        let request = RestoreRequest(paths: paths?.map(path) ?? [folder], target: target, initiator: "cli")
        guard case .restorePreview(let preview) = try await engine.expect(.previewRestore(request)) else {
            throw ScenarioFailure("no restore preview")
        }
        let confirm = RestoreConfirm(planHash: preview.planHash, allowDeletes: true, unlockLocked: unlock, initiator: "cli")
        guard case .restoreResult(let result) = try await engine.expect(.confirmRestore(confirm)) else {
            throw ScenarioFailure("no restore result")
        }
        return result
    }

    /// Restores the whole folder to `point` and checks it is exactly as it was then.
    @discardableResult
    func expectRestored(to point: Point, sourceLocation: SourceLocation = #_sourceLocation) async throws -> RestoreResultInfo {
        let result = try await restore(to: .snapshot(point.snapshot.id))
        #expect(result.isComplete, "not restored: \(result.notRestored)", sourceLocation: sourceLocation)
        let now = try await digest()
        let differences = now.differences(from: point.digest)
        #expect(differences.isEmpty, "after restoring to \(point.snapshot.label ?? "\(point.snapshot.id)"):\n\(differences.joined(separator: "\n"))",
                sourceLocation: sourceLocation)
        return result
    }

    /// Undoes `restore` (back to its "before restore" snapshot) and checks the folder is `expected`.
    func expectUndone(_ restore: RestoreResultInfo, back expected: TreeDigest,
                      sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let undo = try await self.restore(to: .beforeRestore(restore.beforeSnapshotID))
        #expect(undo.isComplete, "not undone: \(undo.notRestored)", sourceLocation: sourceLocation)
        let differences = try await digest().differences(from: expected)
        #expect(differences.isEmpty, "after the undo:\n\(differences.joined(separator: "\n"))", sourceLocation: sourceLocation)
    }

    /// Checks that the newest recorded state equals the disk.
    func expectHistoryMatchesDisk(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let journal = try #require(await engine.currentJournal)
        guard let info = try await engine.folderInfo(folder) else { throw ScenarioFailure("folder not listed") }
        try await UndoKitIntegrationTests.expectHistoryMatchesDisk(
            journal: journal, folder: info.id, watched: folder,
            layout: StoreLayout(root: locations.storeRoot), sourceLocation: sourceLocation)
    }

    func stop() async { await engine.stop() }
}

struct ScenarioFailure: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

func realPath(_ path: String) throws -> String {
    guard let resolved = realpath(path, nil) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// The result of a command run by `runTool`.
struct ToolOutput: Sendable {
    var status: Int32
    var output: String
}

private let toolQueue = DispatchQueue(label: "agentundo-tests.tools")

/// Runs `executable` (an absolute path) in `directory` with exactly `environment` (nothing is
/// inherited, so no user configuration is read), on a queue of its own: waiting for a process
/// never blocks the concurrency pool. Output and errors are returned together.
func runTool(_ executable: String, _ arguments: [String], in directory: String,
             environment: [String: String] = [:]) async throws -> ToolOutput {
    try await withCheckedThrowingContinuation { continuation in
        toolQueue.async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.currentDirectoryURL = URL(fileURLWithPath: directory)
            process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C"].merging(environment) { $1 }
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.standardInput = FileHandle.nullDevice
            do {
                try process.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: ToolOutput(status: process.terminationStatus,
                                                          output: String(decoding: data, as: UTF8.self)))
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

@Suite("Scenario engine", .temporaryAPFSVolume(sizeMegabytes: 300), .timeLimit(.minutes(5)))
struct ScenarioEngineTests {
    @Test("checkpoints keep the folder's digest; restoring to one brings it back exactly, and the undo returns to after",
          .safety("M01", "R3"))
    func checkpointRestoreUndo() async throws {
        let scenario = try await ScenarioEngine(named: "project")
        try Data("one".utf8).write(to: URL(fileURLWithPath: scenario.path("a.txt")))
        #expect(mkdir(scenario.path("src"), 0o755) == 0)
        try Data("print(1)".utf8).write(to: URL(fileURLWithPath: scenario.path("src/main.swift")))
        try await scenario.watch()
        let first = try await scenario.checkpoint("first")

        try Data("two".utf8).write(to: URL(fileURLWithPath: scenario.path("a.txt")))
        #expect(unlink(scenario.path("src/main.swift")) == 0)
        #expect(symlink("a.txt", scenario.path("link")) == 0)
        let second = try await scenario.checkpoint("second")
        #expect(second.digest != first.digest)

        let restore = try await scenario.expectRestored(to: first)
        try await scenario.expectUndone(restore, back: second.digest)
        let output = try await runTool("/bin/ls", ["-1"], in: scenario.folder)
        #expect(output.status == 0 && output.output.split(separator: "\n").sorted() == ["a.txt", "link", "src"])
        try await scenario.expectHistoryMatchesDisk()
        await scenario.stop()
    }
}
