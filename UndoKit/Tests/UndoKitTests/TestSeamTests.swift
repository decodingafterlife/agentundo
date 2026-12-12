import Foundation
import Testing
import UndoTestSupport
import UndoIPC
@testable import UndoKit
@testable import UndoTestSupport

@Suite("Engine locations", .timeLimit(.minutes(5)))
struct EngineLocationsTests {
    @Test("init(root:) lays out store, database and spool under one directory")
    func layout() {
        let root = URL(fileURLWithPath: "/Volumes/UndoTest/AgentUndo", isDirectory: true)
        let locations = EngineLocations(root: root)
        #expect(locations.storeRoot.path == "/Volumes/UndoTest/AgentUndo/store.noindex")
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

@Suite("Test wall clock", .timeLimit(.minutes(5)))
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

@Suite("Stale test image selection", .timeLimit(.minutes(5)))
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

@Suite("hdiutil wrapper", .timeLimit(.minutes(5)))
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

/// A fake hdiutil, diskutil and lsof, modelling the states seen on real systems: a detach by mount
/// point fails with "No such file or directory" once the volume is unmounted, even though its disk
/// is still attached, and device numbers are reused by whatever disk attaches next.
private final class FakeDiskSystem {
    static let imagePath = "/nonexistent/agentundo-tests-1-X/undotest.sparseimage"
    static let mountPoint = "/nonexistent/agentundo-tests-1-X/volume"
    static let otherImagePath = "/nonexistent/someone-else.dmg"

    var attached = true
    var mounted = true
    /// Our image's devices: its whole disk, its APFS container and the volume.
    var devices = ["/dev/disk9", "/dev/disk10", "/dev/disk10s1"]
    /// Another attached image's devices, if any.
    var otherDevices: [String] = []
    /// Devices of the other image that a command tried to detach or unmount.
    var touchedOtherDevices: [String] = []
    /// Plain detaches that unmount the volume but fail to eject the disk.
    var unmountOnlyDetaches = 0
    /// Whether every detach fails with "Resource busy".
    var busy = false
    /// Whether `diskutil unmountDisk force` clears the busy state.
    var diskutilFreesVolume = false
    /// Runs after each detach or diskutil command, to change the system between attempts.
    var afterCommand: ((FakeDiskSystem) -> Void)?
    var commands: [[String]] = []
    /// Forced detaches, after the volume is unmounted, that still fail to eject the disk (something
    /// holds the device itself).
    var deviceHeldDetaches = 0
    var pauses: [Double] = []

    var tools: Hdiutil.DetachTools {
        Hdiutil.DetachTools(run: { self.run($0) }, pause: { self.pauses.append($0) })
    }

    var detachCommands: [String] {
        commands.filter { $0[0] != Hdiutil.lsofPath && $0.dropFirst() != ["info"] }
            .map { $0.dropFirst().joined(separator: " ") }
    }

    func run(_ command: [String]) -> Hdiutil.ToolResult {
        let arguments = Array(command.dropFirst())
        if arguments != ["info", "-plist"] { commands.append(command) }
        switch (command[0], arguments.first) {
        case (Hdiutil.hdiutilPath, "info"): return arguments.count > 1 ? infoPlist() : .init(status: 0, stdout: "framework : 1")
        case (Hdiutil.lsofPath, _):
            return .init(status: 0, stdout: "COMMAND PID USER FD TYPE NAME\nmds_stores 321 root 5r REG \(Self.mountPoint)/.Spotlight-V100")
        default:
            // diskutil eject [force] <device> | diskutil unmountDisk force <device>
            let target = arguments.last ?? ""
            let result = arguments.first == "unmountDisk" ? unmountDisk(target) : detach(target)
            afterCommand?(self)
            return result
        }
    }

    private func unmountDisk(_ target: String) -> Hdiutil.ToolResult {
        if otherDevices.contains(target) { touchedOtherDevices.append(target); return .init(status: 0) }
        if diskutilFreesVolume { busy = false; mounted = false }
        return .init(status: 0)
    }

    private func detach(_ target: String) -> Hdiutil.ToolResult {
        if otherDevices.contains(target) { touchedOtherDevices.append(target); return .init(status: 0) }
        if target == Self.mountPoint && !mounted {
            return .init(status: 1, stderr: "Unable to find disk for /nonexistent")
        }
        if busy {
            return .init(status: 1, stderr: "Unmount of disk9 failed: at least one volume could not be unmounted\n"
                         + "Unmount was dissented by PID 321 (/System/Library/Frameworks/CoreServices.framework/mds_stores)")
        }
        if deviceHeldDetaches > 0 {
            deviceHeldDetaches -= 1
            mounted = false
            return .init(status: 1, stderr: "Disk /dev/disk9 couldn't be ejected: Resource busy")
        }
        if unmountOnlyDetaches > 0 {
            unmountOnlyDetaches -= 1
            mounted = false
            return .init(status: 1, stderr: "Disk /dev/disk9 couldn't be ejected: Resource busy")
        }
        attached = false
        mounted = false
        return .init(status: 0, stdout: "Disk /dev/disk9 ejected")
    }

    private func infoPlist() -> Hdiutil.ToolResult {
        var images: [[String: Any]] = []
        if attached {
            let entities: [[String: Any]] = devices.map { device in
                device.hasSuffix("s1") && mounted ? ["dev-entry": device, "mount-point": Self.mountPoint]
                                                  : ["dev-entry": device]
            }
            images.append(["image-path": Self.imagePath, "system-entities": entities])
        }
        if !otherDevices.isEmpty {
            images.append(["image-path": Self.otherImagePath,
                           "system-entities": otherDevices.map { ["dev-entry": $0] }])
        }
        let data = try! PropertyListSerialization.data(
            fromPropertyList: ["images": images, "framework": "1"], format: .xml, options: 0)
        return .init(status: 0, stdout: String(decoding: data, as: UTF8.self))
    }
}

@Suite("Detaching test images", .timeLimit(.minutes(5)))
struct DetachTests {
    @Test("the detach target is the image's whole disk, not a partition or the mount point")
    func targetIsWholeDisk() {
        let image = Hdiutil.AttachedImage(imagePath: "/x", mountPoints: ["/m"],
                                          devEntries: ["/dev/disk9s1", "/dev/disk9", "/dev/disk10"])
        #expect(Hdiutil.detachTarget(of: image) == "/dev/disk9")
    }

    @Test("a volume left unmounted but attached by a failed detach is still detached, by its device")
    func unmountedButAttached() throws {
        let fake = FakeDiskSystem()
        fake.unmountOnlyDetaches = 1
        try Hdiutil.detachBlocking(imagePath: FakeDiskSystem.imagePath, tools: fake.tools)
        #expect(!fake.attached)
        #expect(fake.commands.filter { $0[0] == Hdiutil.hdiutilPath }.allSatisfy { $0[2] == "/dev/disk9" })
    }

    @Test("a busy volume is force-detached after three plain attempts")
    func busyThenForce() throws {
        let fake = FakeDiskSystem()
        fake.busy = true
        fake.diskutilFreesVolume = true
        try Hdiutil.detachBlocking(imagePath: FakeDiskSystem.imagePath, tools: fake.tools)
        #expect(!fake.attached)
        #expect(fake.detachCommands == ["eject /dev/disk9", "eject /dev/disk9", "eject /dev/disk9",
                             "eject force /dev/disk9", "unmountDisk force /dev/disk9",
                             "eject force /dev/disk9"])
        #expect(fake.pauses == [0.5, 0.5])
    }

    @Test("a disk whose eject stays busy after the volume is unmounted is retried, paced, until released")
    func deviceHeldAfterUnmount() throws {
        let fake = FakeDiskSystem()
        // Plain and forced detaches unmount it but cannot eject, as seen on loaded CI runners,
        // until the device is released after four paced retries.
        fake.deviceHeldDetaches = 3 + 1 + 1 + 3
        try Hdiutil.detachBlocking(imagePath: FakeDiskSystem.imagePath, tools: fake.tools)
        #expect(!fake.attached)
        #expect(fake.detachCommands == ["eject /dev/disk9", "eject /dev/disk9", "eject /dev/disk9",
                                        "eject force /dev/disk9", "unmountDisk force /dev/disk9"]
                                       + Array(repeating: "eject force /dev/disk9", count: 5))
        #expect(fake.pauses == [0.5, 0.5] + Array(repeating: Hdiutil.releasePause, count: 4))
        // The device nodes were checked, not only the mount point.
        #expect(fake.commands.contains { $0[0] == Hdiutil.lsofPath && $0.contains("/dev/disk9") })
    }

    @Test("an image that stays attached throws with every attempt's status and stderr, lsof and hdiutil info")
    func failureExplainsItself() throws {
        let fake = FakeDiskSystem()
        fake.busy = true
        let error = try #require(throws: Hdiutil.DetachFailure.self) {
            try Hdiutil.detachBlocking(imagePath: FakeDiskSystem.imagePath, tools: fake.tools)
        }
        #expect(fake.attached)
        #expect(error.attempts.count == 6 + Hdiutil.releaseAttempts)
        #expect(fake.pauses.count == 2 + Hdiutil.releaseAttempts)
        #expect(error.attempts.allSatisfy { $0.contains("exit ") })
        #expect(error.attempts[0].contains("exit 1") && error.attempts[0].contains("dissented by PID 321"))
        let text = error.description
        #expect(text.hasPrefix("could not detach test image \(FakeDiskSystem.imagePath): still attached"))
        #expect(text.contains("mds_stores 321"))
        #expect(text.contains("framework : 1"))
    }

    @Test("a device that changes owner between attempts is never detached", .safety("R8"))
    func deviceReassignedWhileOursIsAttached() throws {
        let fake = FakeDiskSystem()
        fake.busy = true
        // After the first failed detach, our image shows up on new devices and /dev/disk9 now
        // belongs to another image.
        fake.afterCommand = { fake in
            fake.devices = ["/dev/disk11", "/dev/disk12", "/dev/disk12s1"]
            fake.otherDevices = ["/dev/disk9"]
        }
        let error = try #require(throws: Hdiutil.DetachFailure.self) {
            try Hdiutil.detachBlocking(imagePath: FakeDiskSystem.imagePath, tools: fake.tools)
        }
        #expect(fake.detachCommands == ["eject /dev/disk9"])
        #expect(fake.touchedOtherDevices.isEmpty)
        #expect(error.reason.contains("/dev/disk9 now belongs to \(FakeDiskSystem.otherImagePath)"))
        #expect(error.attempts.count == 1)
    }

    @Test("when our image goes away and its device is reused, detach stops without touching the device", .safety("R8"))
    func imageGoneAndDeviceReused() throws {
        let fake = FakeDiskSystem()
        fake.busy = true
        fake.afterCommand = { fake in
            fake.attached = false
            fake.otherDevices = ["/dev/disk9"]
        }
        try Hdiutil.detachBlocking(imagePath: FakeDiskSystem.imagePath, tools: fake.tools)
        #expect(fake.detachCommands == ["eject /dev/disk9"])
        #expect(fake.touchedOtherDevices.isEmpty)
    }

    @Test("ownership is checked again right before the force and diskutil steps")
    func reassignedBeforeDiskutil() throws {
        let fake = FakeDiskSystem()
        fake.busy = true
        fake.afterCommand = { fake in
            // The device changes hands right after the first force detach fails.
            if fake.detachCommands.last == "eject force /dev/disk9" {
                fake.devices = ["/dev/disk11"]
                fake.otherDevices = ["/dev/disk9"]
            }
        }
        #expect(throws: Hdiutil.DetachFailure.self) {
            try Hdiutil.detachBlocking(imagePath: FakeDiskSystem.imagePath, tools: fake.tools)
        }
        #expect(fake.detachCommands.last == "eject force /dev/disk9")
        #expect(!fake.detachCommands.contains { $0.hasPrefix("unmountDisk") })
        #expect(fake.touchedOtherDevices.isEmpty)
    }

    @Test("an image that is not attached needs no detach")
    func notAttached() throws {
        let fake = FakeDiskSystem()
        fake.attached = false
        try Hdiutil.detachBlocking(imagePath: FakeDiskSystem.imagePath, tools: fake.tools)
        #expect(fake.commands.isEmpty)
    }
}

@Suite("Stale image cleanup when hdiutil fails", .timeLimit(.minutes(5)))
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
            detach: { _ in detachCalls += 1 })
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
            detach: { _ in })
        #expect(FileManager.default.fileExists(atPath: folder.path))
        #expect(report.removedFolders.isEmpty)
    }

    @Test("with working listings the same leftover folder is removed")
    func workingListingRemovesLeftover() throws {
        let (root, folder) = try makeLeftover()
        defer { try? FileManager.default.removeItem(at: root) }
        let report = StaleImageCleanup.runBlocking(
            root: canonicalPath(root.path), isAlive: { _ in false },
            listImages: { [] }, detach: { _ in })
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(report.removedFolders.count == 1)
    }
}
