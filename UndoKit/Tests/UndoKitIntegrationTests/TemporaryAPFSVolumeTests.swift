import Darwin
import Foundation
import Testing
import UndoTestSupport
import UndoKit
@testable import UndoTestSupport

private func device(of url: URL) throws -> dev_t {
    var info = stat()
    guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    return info.st_dev
}

private func clone(_ source: URL, to destination: URL) -> Int32 {
    clonefile(source.path, destination.path, 0) == 0 ? 0 : errno
}

/// A PID that belonged to a process which has exited. Awaited, never blocking the concurrency pool.
private func deadPID() async throws -> pid_t {
    let pid: pid_t = try await withCheckedThrowingContinuation { continuation in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        process.terminationHandler = { continuation.resume(returning: $0.processIdentifier) }
        do { try process.run() } catch { continuation.resume(throwing: error) }
    }
    #expect(!StaleImageCleanup.isProcessAlive(pid))
    return pid
}

/// A private parent directory, so these tests never race the process-wide cleanup.
private func makePrivateParent() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("agentundo-cleanup-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    return url
}

@Suite("Temporary APFS volume", .temporaryAPFSVolume, .timeLimit(.minutes(5)))
struct TemporaryAPFSVolumeTests {
    @Test("the volume is a writable APFS volume separate from the temp directory", .safety("R8"))
    func isSeparateAPFSVolume() throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        #expect(volume.fileSystemType == "apfs")
        #expect(try device(of: volume.root) != device(of: FileManager.default.temporaryDirectory))
        let dir = try volume.makeScratchDirectory()
        try Data("hello".utf8).write(to: dir.appendingPathComponent("a.txt"))
        #expect(try Data(contentsOf: dir.appendingPathComponent("a.txt")) == Data("hello".utf8))
    }

    @Test("every test on a temporary volume runs through the test gate, so disk-image work is never ungated")
    func gated() async throws {
        #expect(ExclusiveTestWork.isHeld)
        try await ExclusiveTestWork.run { #expect(ExclusiveTestWork.isHeld) }  // reentrant: no deadlock
    }

    @Test("a test with its own volume trait gets its own volume, not the suite's",
          .temporaryAPFSVolume(sizeMegabytes: 400))
    func ownVolume() throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        var info = statfs()
        #expect(statfs(volume.root.path, &info) == 0)
        #expect(Int64(info.f_blocks) * Int64(info.f_bsize) > 300 * 1_024 * 1_024)  // the suite's is 200 MB
        #expect(ExclusiveTestWork.isHeld)
    }

    @Test("clones work within the volume and fail with EXDEV across volumes")
    func cloneStaysOnVolume() throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let dir = try volume.makeScratchDirectory()
        let source = dir.appendingPathComponent("source.txt")
        try Data("data".utf8).write(to: source)
        #expect(clone(source, to: dir.appendingPathComponent("clone.txt")) == 0)

        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("clone-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outside) }
        #expect(clone(source, to: outside) == EXDEV)
    }

    @Test("engine locations are on the same volume as the watched folders")
    func engineLocationsShareTheVolume() throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let watched = try volume.makeScratchDirectory(named: "watched")
        let locations = try volume.makeEngineLocations()
        try FileManager.default.createDirectory(at: locations.storeRoot, withIntermediateDirectories: true)
        #expect(try device(of: locations.storeRoot) == device(of: watched))
        #expect(try device(of: locations.spoolDirectory) == device(of: watched))
        #expect(locations.databaseURL.path.hasPrefix(volume.root.path))
    }

    @Test("parallel tests each get their own empty directory", arguments: 0..<8)
    func parallelScratchDirectories(index: Int) throws {
        let dir = try TemporaryAPFSVolume.requireCurrent().makeScratchDirectory()
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        try Data("\(index)".utf8).write(to: dir.appendingPathComponent("marker"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["marker"])
    }

    @Test("a live image from another suite in this process survives cleanup", .safety("R8"))
    func liveImageSurvivesCleanup() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let report = await StaleImageCleanup.run()
        #expect(!report.detachedImages.contains(volume.imageURL.path))
        #expect(try await volume.isAttached())
        let dir = try volume.makeScratchDirectory()
        try Data("still here".utf8).write(to: dir.appendingPathComponent("after-cleanup"))
    }
}

@Suite("Temporary APFS volume lifecycle", .timeLimit(.minutes(5)))
struct TemporaryAPFSVolumeLifecycleTests {
    @Test("destroy detaches the image and deletes its folder", .safety("R8"))
    func destroyRemovesEverything() async throws {
        let volume = try await TemporaryAPFSVolume.create(sizeMegabytes: 50)
        #expect(try await volume.isAttached())
        try await volume.destroy()
        #expect(try await !volume.isAttached())
        #expect(!FileManager.default.fileExists(atPath: volume.folder.path))
    }

    @Test("a volume with a file still open on it is force-detached and its folder deleted")
    func destroyWithOpenFile() async throws {
        let volume = try await TemporaryAPFSVolume.create(sizeMegabytes: 50)
        let path = try volume.makeScratchDirectory().appendingPathComponent("held").path
        let fd = open(path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
        #expect(fd >= 0)
        defer { if fd >= 0 { close(fd) } }
        try await volume.destroy()
        #expect(try await !volume.isAttached())
        #expect(!FileManager.default.fileExists(atPath: volume.folder.path))
    }

    @Test("an image whose owner process died is detached and removed; a live owner's is kept", .safety("R8"))
    func deadOwnersImageIsCleanedUp() async throws {
        let parent = try makePrivateParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let stale = try await TemporaryAPFSVolume.create(in: parent, ownerPID: try await deadPID(), sizeMegabytes: 50)
        let live = try await TemporaryAPFSVolume.create(in: parent, ownerPID: getpid(), sizeMegabytes: 50)

        let report = await StaleImageCleanup.run(root: parent)

        #expect(try await !stale.isAttached())
        #expect(!FileManager.default.fileExists(atPath: stale.folder.path))
        #expect(report.removedFolders.count == 1)
        #expect(try await live.isAttached())
        #expect(FileManager.default.fileExists(atPath: live.folder.path))
        try await live.destroy()
        try await stale.destroy()
    }

    @Test("a leftover folder of a dead process is removed only if it holds nothing but our files", .safety("R8"))
    func leftoverFolders() async throws {
        let parent = try makePrivateParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let fm = FileManager.default
        let pid = try await deadPID()

        let ours = parent.appendingPathComponent(StaleImageCleanup.folderName(ownerPID: pid))
        try fm.createDirectory(at: ours.appendingPathComponent("volume"), withIntermediateDirectories: true)
        fm.createFile(atPath: ours.appendingPathComponent("undotest.sparseimage").path, contents: Data())

        let foreign = parent.appendingPathComponent(StaleImageCleanup.folderName(ownerPID: pid))
        try fm.createDirectory(at: foreign, withIntermediateDirectories: true)
        fm.createFile(atPath: foreign.appendingPathComponent("someone-elses-file").path, contents: Data())

        let report = await StaleImageCleanup.run(root: parent)

        #expect(!fm.fileExists(atPath: ours.path))
        #expect(fm.fileExists(atPath: foreign.appendingPathComponent("someone-elses-file").path))
        #expect(report.kept.contains { $0.contains("unexpected contents") })
    }
}
