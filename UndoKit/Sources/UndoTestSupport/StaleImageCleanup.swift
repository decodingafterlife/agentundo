import Darwin
import Foundation

/// Removes disk images left behind by test processes that died before tearing them down.
///
/// Only images in folders named `agentundo-tests-<pid>-<uuid>` directly under the given root are
/// considered, and only when process `<pid>` is no longer running. Images of live processes,
/// including other suites in this process and other test processes running in parallel, are never
/// touched. A dead PID that has been reused by another process only delays cleanup; it never causes
/// a live image to be removed.
public enum StaleImageCleanup {
    static let folderPrefix = "agentundo-tests-"
    static let imageFileName = "undotest.sparseimage"
    static let mountDirectoryName = "volume"
    static let volumeName = "UndoTest"

    public struct Report: Sendable, Equatable {
        public var detachedImages: [String] = []
        public var removedFolders: [String] = []
        /// Stale images or folders left in place because they could not be cleaned safely, with the reason.
        public var kept: [String] = []
    }

    static func folderName(ownerPID: pid_t, id: UUID = UUID()) -> String {
        "\(folderPrefix)\(ownerPID)-\(id.uuidString)"
    }

    /// The owning PID encoded in a folder name, or nil if the name is not exactly ours.
    static func ownerPID(ofFolderNamed name: String) -> pid_t? {
        guard name.hasPrefix(folderPrefix) else { return nil }
        let rest = name.dropFirst(folderPrefix.count)
        guard let dash = rest.firstIndex(of: "-"),
              let pid = pid_t(rest[..<dash]), pid > 0,
              UUID(uuidString: String(rest[rest.index(after: dash)...])) != nil else {
            return nil
        }
        return pid
    }

    public static func isProcessAlive(_ pid: pid_t) -> Bool {
        // EPERM: the process exists but belongs to someone else. Treat as alive.
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// Pure selection, separated from side effects for unit testing.
    static func staleImages(
        _ images: [Hdiutil.AttachedImage], root: String, isAlive: (pid_t) -> Bool
    ) -> [Hdiutil.AttachedImage] {
        images.filter { image in
            let folder = (image.imagePath as NSString).deletingLastPathComponent
            let folderName = (folder as NSString).lastPathComponent
            guard (folder as NSString).deletingLastPathComponent == root,
                  (image.imagePath as NSString).lastPathComponent == imageFileName,
                  let pid = ownerPID(ofFolderNamed: folderName),
                  !isAlive(pid) else {
                return false
            }
            let expectedMount = (folder as NSString).appendingPathComponent(mountDirectoryName)
            return !image.mountPoints.isEmpty && image.mountPoints.allSatisfy { $0 == expectedMount }
        }
    }

    /// Detaches stale images and removes stale folders under `root`. Never throws: problems are
    /// reported in `kept`. Runs on the hdiutil queue, never on the Swift concurrency pool.
    @discardableResult
    public static func run(
        root: URL = FileManager.default.temporaryDirectory,
        isAlive: @escaping @Sendable (pid_t) -> Bool = isProcessAlive
    ) async -> Report {
        let rootPath = canonicalPath(root.path)
        return (try? await Hdiutil.perform {
            runBlocking(root: rootPath, isAlive: isAlive,
                        listImages: { try Hdiutil.attachedImagesBlocking() },
                        detach: { try Hdiutil.detachBlocking(mountPoint: $0, imagePath: $1) })
        }) ?? Report(kept: ["cleanup did not run"])
    }

    /// The cleanup itself, with hdiutil injected so the failure paths can be unit-tested.
    /// If the attached images cannot be listed, nothing is detached or deleted.
    static func runBlocking(
        root rootPath: String,
        isAlive: (pid_t) -> Bool,
        listImages: () throws -> [Hdiutil.AttachedImage],
        detach: (_ mountPoint: String, _ imagePath: String) throws -> Bool,
        volumeName nameOf: (String) -> String? = { mount in
            try? URL(fileURLWithPath: mount).resourceValues(forKeys: [.volumeNameKey]).volumeName
        }
    ) -> Report {
        var report = Report()
        let attached: [Hdiutil.AttachedImage]
        do {
            attached = try listImages()
        } catch {
            report.kept.append("hdiutil info failed, nothing cleaned: \(error)")
            return report
        }

        for image in staleImages(attached, root: rootPath, isAlive: isAlive) {
            let mount = image.mountPoints[0]
            let name = nameOf(mount)
            guard name == volumeName else {
                report.kept.append("\(image.imagePath): volume name is \(name ?? "unknown")")
                continue
            }
            if (try? detach(mount, image.imagePath)) == true {
                report.detachedImages.append(image.imagePath)
            } else {
                report.kept.append("\(image.imagePath): could not detach")
            }
        }

        // Re-list: a folder is only deleted when its image is known not to be attached.
        let stillAttached: Set<String>
        do {
            stillAttached = Set(try listImages().map(\.imagePath))
        } catch {
            report.kept.append("hdiutil info failed, no folders removed: \(error)")
            return report
        }
        let children = (try? FileManager.default.contentsOfDirectory(atPath: rootPath)) ?? []
        for child in children {
            guard let pid = ownerPID(ofFolderNamed: child), !isAlive(pid) else { continue }
            let folder = (rootPath as NSString).appendingPathComponent(child)
            let image = (folder as NSString).appendingPathComponent(imageFileName)
            if stillAttached.contains(canonicalPath(image)) {
                report.kept.append("\(folder): image still attached")
            } else if !containsOnlyOurFiles(folder) {
                report.kept.append("\(folder): unexpected contents")
            } else if (try? FileManager.default.removeItem(atPath: folder)) != nil {
                report.removedFolders.append(folder)
            } else {
                report.kept.append("\(folder): could not remove")
            }
        }
        return report
    }

    /// The folder holds nothing but our image file and our (empty) mount directory.
    static func containsOnlyOurFiles(_ folder: String) -> Bool {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: folder) else { return false }
        for entry in entries {
            switch entry {
            case imageFileName:
                continue
            case mountDirectoryName:
                let mount = (folder as NSString).appendingPathComponent(entry)
                guard (try? fm.contentsOfDirectory(atPath: mount))?.isEmpty == true else { return false }
            default:
                return false
            }
        }
        return true
    }
}
