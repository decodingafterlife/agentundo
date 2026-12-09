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
