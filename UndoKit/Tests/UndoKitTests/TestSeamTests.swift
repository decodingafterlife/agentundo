import Foundation
import Testing
import UndoIPC
@testable import UndoKit
@testable import UndoTestSupport

@Suite("Engine locations")
struct EngineLocationsTests {
    @Test("init(root:) lays out store, database and spool under one directory")
    func layout() {
        let root = URL(fileURLWithPath: "/Volumes/UndoTest/AgentUndo", isDirectory: true)
        let locations = EngineLocations(root: root)
        #expect(locations.storeRoot.path == "/Volumes/UndoTest/AgentUndo/store")
        #expect(locations.databaseURL.path == "/Volumes/UndoTest/AgentUndo/history.sqlite")
        #expect(locations.spoolDirectory.path == "/Volumes/UndoTest/AgentUndo")
    }

    @Test("production locations are in Application Support and computing them creates nothing")
    func production() throws {
        let locations = try #require(EngineLocations.production())
        #expect(locations.spoolDirectory.path.hasSuffix("/Library/Application Support/AgentUndo"))
        #expect(locations.spoolDirectory == MissedCheckpointSpool.defaultDirectory())
        // Rule 8: this test only computes paths; it never touches them.
    }
}

@Suite("Test wall clock")
struct TestWallClockTests {
    @Test func startsWhereToldAndOnlyMovesWhenAdvanced() {
        let start = Date(timeIntervalSince1970: 1_000)
        let clock = TestWallClock(start)
        #expect(clock.now() == start)
        clock.advance(by: 31 * 24 * 3600)
        #expect(clock.now() == start.addingTimeInterval(31 * 24 * 3600))
        clock.set(start)
        #expect(clock.now() == start)
    }

    @Test func systemClockIsNow() {
        let delta = SystemWallClock().now().timeIntervalSinceNow
        #expect(abs(delta) < 1)
    }
}

@Suite("Stale test image selection")
struct StaleImageSelectionTests {
    private let root = "/private/var/folders/xx/T"
    private let uuid = "6F9619FF-8B86-D011-B42D-00C04FC964FF"

    private func image(pid: String, root: String? = nil, imageName: String = "undotest.sparseimage",
                       mount: String? = nil) -> Hdiutil.AttachedImage {
        let folder = "\(root ?? self.root)/agentundo-tests-\(pid)-\(uuid)"
        return Hdiutil.AttachedImage(imagePath: "\(folder)/\(imageName)",
                                     mountPoints: [mount ?? "\(folder)/volume"], devEntries: ["/dev/disk9s1"])
    }

    private func select(_ images: [Hdiutil.AttachedImage], alive: Set<pid_t> = []) -> [Hdiutil.AttachedImage] {
        StaleImageCleanup.staleImages(images, root: root, isAlive: { alive.contains($0) })
    }

    @Test func parsesOwnerPIDOnlyFromExactFolderNames() {
        #expect(StaleImageCleanup.ownerPID(ofFolderNamed: "agentundo-tests-123-\(uuid)") == 123)
        #expect(StaleImageCleanup.ownerPID(ofFolderNamed: "agentundo-tests-123") == nil)
        #expect(StaleImageCleanup.ownerPID(ofFolderNamed: "agentundo-tests-abc-\(uuid)") == nil)
        #expect(StaleImageCleanup.ownerPID(ofFolderNamed: "agentundo-tests-0-\(uuid)") == nil)
        #expect(StaleImageCleanup.ownerPID(ofFolderNamed: "agentundo-tests-123-not-a-uuid") == nil)
        #expect(StaleImageCleanup.ownerPID(ofFolderNamed: "other-123-\(uuid)") == nil)
    }

    @Test func selectsDeadOwnersImage() {
        #expect(select([image(pid: "123")]).count == 1)
    }

    @Test func neverSelectsLiveOwnersImage() {
        #expect(select([image(pid: "123")], alive: [123]).isEmpty)
    }

    @Test func ignoresImagesOutsideRoot() {
        #expect(select([image(pid: "123", root: "/Users/someone/Desktop")]).isEmpty)
        #expect(select([image(pid: "123", root: "\(root)/nested")]).isEmpty)
    }

    @Test func ignoresUnexpectedImageNameOrMountPoint() {
        #expect(select([image(pid: "123", imageName: "photos.dmg")]).isEmpty)
        #expect(select([image(pid: "123", mount: "/Volumes/UndoTest")]).isEmpty)
    }

    @Test func parsesHdiutilInfo() {
        let info: [String: Any] = ["images": [
            ["image-path": "/nonexistent/a.sparseimage",
             "system-entities": [["dev-entry": "/dev/disk9"], ["dev-entry": "/dev/disk9s1", "mount-point": "/nonexistent/m"]]],
            ["no-path": true],
        ]]
        let images = Hdiutil.parseInfo(info)
        #expect(images == [Hdiutil.AttachedImage(imagePath: "/nonexistent/a.sparseimage",
                                                 mountPoints: ["/nonexistent/m"],
                                                 devEntries: ["/dev/disk9", "/dev/disk9s1"])])
    }
}

@Suite("hdiutil wrapper")
struct HdiutilWrapperTests {
    private struct FakeFailure: Error {}

    private static let emptyInfo = try! PropertyListSerialization.data(
        fromPropertyList: ["images": [Any](), "framework": "1"], format: .xml, options: 0)

    @Test("hdiutil work runs on its private queue, never on the Swift concurrency pool")
    func runsOnPrivateQueue() async throws {
        let label = try await Hdiutil.perform { String(cString: __dispatch_queue_get_label(nil)) }
        #expect(label == Hdiutil.queueLabel)
    }

    @Test("hdiutil info is retried after transient failures")
    func infoIsRetried() throws {
        var calls = 0
        let images = try Hdiutil.attachedImagesBlocking(retryDelay: 0) { _ in
            calls += 1
            if calls < 3 { throw FakeFailure() }
            return Self.emptyInfo
        }
        #expect(images.isEmpty)
        #expect(calls == 3)
    }

    @Test("hdiutil info that keeps failing throws instead of reporting no images")
    func persistentInfoFailureThrows() {
        #expect(throws: FakeFailure.self) {
            _ = try Hdiutil.attachedImagesBlocking(retryDelay: 0) { _ in throw FakeFailure() }
        }
        #expect(throws: (any Error).self) {
            _ = try Hdiutil.attachedImagesBlocking(retryDelay: 0) { _ in Data("not a plist".utf8) }
        }
    }
}

@Suite("Stale image cleanup when hdiutil fails")
struct StaleImageCleanupFailureTests {
    private struct FakeFailure: Error {}

    /// A dead process's leftover folder holding only our files: normally removed.
    private func makeLeftover() throws -> (root: URL, folder: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentundo-cleanup-unit-\(UUID().uuidString)", isDirectory: true)
        let folder = root.appendingPathComponent(StaleImageCleanup.folderName(ownerPID: 99_999))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("volume"),
                                                withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: folder.appendingPathComponent("undotest.sparseimage").path,
                                       contents: Data())
        return (root, folder)
    }

    @Test("nothing is detached or deleted when attached images cannot be listed")
    func listingFailureCleansNothing() throws {
        let (root, folder) = try makeLeftover()
        defer { try? FileManager.default.removeItem(at: root) }
        var detachCalls = 0
        let report = StaleImageCleanup.runBlocking(
            root: canonicalPath(root.path), isAlive: { _ in false },
            listImages: { throw FakeFailure() },
            detach: { _, _ in detachCalls += 1; return true })
        #expect(detachCalls == 0)
        #expect(FileManager.default.fileExists(atPath: folder.path))
        #expect(report.kept.contains { $0.contains("hdiutil info failed") })
    }

    @Test("no folder is deleted when the second listing fails")
    func secondListingFailureKeepsFolders() throws {
        let (root, folder) = try makeLeftover()
        defer { try? FileManager.default.removeItem(at: root) }
        var listings = 0
        let report = StaleImageCleanup.runBlocking(
            root: canonicalPath(root.path), isAlive: { _ in false },
            listImages: {
                listings += 1
                if listings > 1 { throw FakeFailure() }
                return []
            },
            detach: { _, _ in true })
        #expect(FileManager.default.fileExists(atPath: folder.path))
        #expect(report.removedFolders.isEmpty)
    }

    @Test("with working listings the same leftover folder is removed")
    func workingListingRemovesLeftover() throws {
        let (root, folder) = try makeLeftover()
        defer { try? FileManager.default.removeItem(at: root) }
        let report = StaleImageCleanup.runBlocking(
            root: canonicalPath(root.path), isAlive: { _ in false },
            listImages: { [] }, detach: { _, _ in true })
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(report.removedFolders.count == 1)
    }
}
