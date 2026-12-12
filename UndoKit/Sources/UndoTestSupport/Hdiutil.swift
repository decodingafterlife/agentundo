import Darwin
import Foundation

/// Minimal wrapper around /usr/bin/hdiutil for test disk images.
///
/// Every hdiutil invocation in this process runs one at a time on a private serial queue and is
/// awaited from async code. hdiutil can block for seconds (a slow detach took 10 s on CI); running it
/// on Swift concurrency's cooperative pool starves every other test in the process.
enum Hdiutil {
    struct Failure: Error, CustomStringConvertible {
        let arguments: [String]
        let status: Int32
        let stderr: String

        var description: String {
            "hdiutil \(arguments.joined(separator: " ")) exited \(status): \(stderr)"
        }
    }

    /// One attached disk image, as reported by `hdiutil info -plist`.
    struct AttachedImage: Sendable, Equatable {
        /// Canonical (symlink-resolved) path of the image file.
        var imagePath: String
        var mountPoints: [String]
        var devEntries: [String]
    }

    static let queueLabel = "io.github.decodingafterlife.agentundo.tests.hdiutil"
    private static let queue = DispatchQueue(label: queueLabel)

    /// Runs blocking hdiutil work on the private queue and awaits the result.
    static func perform<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try body() }) }
        }
    }

    static func assertOnQueue() {
        dispatchPrecondition(condition: .onQueue(queue))
    }

    /// Exit status and output of one command-line tool run.
    struct ToolResult: Sendable, Equatable {
        var status: Int32
        var stdout: String
        var stderr: String

        init(status: Int32, stdout: String = "", stderr: String = "") {
            self.status = status
            self.stdout = stdout
            self.stderr = stderr
        }
    }

    /// Runs `hdiutil`, `diskutil` or `lsof` (by absolute path) and returns its status and output
    /// whatever the status. Only call inside `perform`.
    static func runToolBlocking(_ tool: String, _ arguments: [String]) throws -> ToolResult {
        assertOnQueue()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        // stdout first, then stderr: these tools write little to stderr (lsof runs with -w), so the
        // stderr pipe never fills while stdout is being read.
        let output = out.fileHandleForReading.readDataToEndOfFile()
        let errorData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ToolResult(status: process.terminationStatus,
                          stdout: String(decoding: output, as: UTF8.self),
                          stderr: String(decoding: errorData, as: UTF8.self))
    }

    static let hdiutilPath = "/usr/bin/hdiutil"
    static let diskutilPath = "/usr/sbin/diskutil"
    static let lsofPath = "/usr/sbin/lsof"

    /// Runs hdiutil and returns its standard output; throws with the exit status and stderr if it
    /// fails. Only call inside `perform`.
    @discardableResult
    static func runBlocking(_ arguments: [String]) throws -> Data {
        let result = try runToolBlocking(hdiutilPath, arguments)
        guard result.status == 0 else {
            throw Failure(arguments: arguments, status: result.status, stderr: result.stderr)
        }
        return Data(result.stdout.utf8)
    }

    /// Attached images from `hdiutil info -plist`, retried because hdiutil can fail transiently
    /// while other images are attached or detached. Throws rather than ever reporting "none".
    /// Only call inside `perform` (or with a fake `run` in tests).
    static func attachedImagesBlocking(
        attempts: Int = 3,
        retryDelay: useconds_t = 300_000,
        run: ([String]) throws -> Data = { try runBlocking($0) }
    ) throws -> [AttachedImage] {
        var lastError: Error = Failure(arguments: ["info"], status: -1, stderr: "not run")
        for attempt in 0..<attempts {
            do {
                let data = try run(["info", "-plist"])
                guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
                    as? [String: Any], plist["images"] != nil || plist["framework"] != nil else {
                    throw Failure(arguments: ["info", "-plist"], status: 0, stderr: "unexpected output")
                }
                return parseInfo(plist)
            } catch {
                lastError = error
                if attempt < attempts - 1 { usleep(retryDelay) }
            }
        }
        throw lastError
    }

    static func parseInfo(_ info: [String: Any]) -> [AttachedImage] {
        let images = info["images"] as? [[String: Any]] ?? []
        return images.compactMap { image in
            guard let path = image["image-path"] as? String else { return nil }
            let entities = image["system-entities"] as? [[String: Any]] ?? []
            return AttachedImage(
                imagePath: canonicalPath(path),
                mountPoints: entities.compactMap { ($0["mount-point"] as? String).map(canonicalPath) },
                devEntries: entities.compactMap { $0["dev-entry"] as? String })
        }
    }

    static func isAttachedBlocking(imagePath: String) throws -> Bool {
        try attachedImagesBlocking().contains { $0.imagePath == imagePath }
    }

    /// A test image that could not be detached: still attached after every attempt, or its device
    /// was no longer its own. The description lists each attempt with its exit status and stderr,
    /// the processes holding files on the volume, and `hdiutil info`, so a CI failure explains itself.
    struct DetachFailure: Error, CustomStringConvertible {
        let imagePath: String
        let reason: String
        let attempts: [String]
        let holders: [String]
        let info: String

        var description: String {
            """
            could not detach test image \(imagePath): \(reason)
            attempts:
            \(attempts.map { "  " + $0 }.joined(separator: "\n"))
            open files on the volume:
            \(holders.map { "  " + $0 }.joined(separator: "\n"))
            hdiutil info:
            \(info)
            """
        }
    }

    /// What detach needs from the system, injectable so the retry logic can be unit-tested.
    struct DetachTools {
        /// Runs a tool given by absolute path.
        var run: ([String]) throws -> ToolResult
        /// Waits the given number of seconds.
        var pause: (Double) -> Void

        static var system: DetachTools {
            DetachTools(run: { try runToolBlocking($0[0], Array($0.dropFirst())) },
                        pause: { usleep(UInt32($0 * 1_000_000)) })
        }
    }

    /// The device to detach: the image's own whole disk (`/dev/diskN`), which ejects its APFS
    /// container too. Detaching by mount point stops working once the volume is unmounted while the
    /// disk is still attached ("detach failed - No such file or directory"), so every retry would
    /// fail; the device works in every state.
    static func detachTarget(of image: AttachedImage) -> String? {
        image.devEntries.first { entry in
            entry.hasPrefix("/dev/disk") && entry.dropFirst("/dev/disk".count).allSatisfy(\.isNumber)
        }
    }

    /// Detaches the image at `imagePath` by its disk device with `diskutil eject` (which ejects a disk
    /// image's whole disk and detaches the image; `hdiutil detach` is deprecated): three plain ejects
    /// half a second apart, then `diskutil eject force`, then `diskutil unmountDisk force` followed by
    /// `diskutil eject force`, then up to `releaseAttempts` more forced ejects `releasePause` seconds
    /// apart.
    /// Returns once the image is no longer attached; throws `DetachFailure` if it still is.
    ///
    /// The last phase is for a disk whose volume is unmounted but whose eject stays busy: on loaded
    /// CI runners something keeps the device itself open for a few seconds after the unmount, and
    /// the earlier steps run back to back.
    ///
    /// Device numbers are reused as soon as a disk goes away, so a device from an earlier lookup may
    /// by now belong to another disk. Before every command, `hdiutil info` is read again and the
    /// device must still belong to `imagePath`; if the image is gone, detach returns without running
    /// anything more, and if the device belongs to anything else, it throws without detaching.
    ///
    /// When a plain detach fails, records what holds the volume (lsof) and, if a later step
    /// succeeds, writes the attempts to stderr so slow or busy volumes show up in CI logs.
    /// Only call inside `perform` (or with fake `tools` in tests).
    static let releaseAttempts = 6
    static let releasePause = 2.0

    static func detachBlocking(imagePath: String, tools: DetachTools = .system) throws {
        let list = { try attachedImagesBlocking(run: { try runOrThrow(tools, [hdiutilPath] + $0) }) }
        var attempts: [String] = []
        var holders: [String] = []

        func failure(_ reason: String, image: AttachedImage?) -> DetachFailure {
            if let image {
                // What holds it now, after every attempt; the first look may predate the unmount.
                let now = whatHolds(image, tools: tools)
                holders = holders.isEmpty ? now : holders + ["at the end:"] + now
            }
            let info = (try? tools.run([hdiutilPath, "info"]))?.stdout ?? "(hdiutil info failed)"
            return DetachFailure(imagePath: imagePath, reason: reason, attempts: attempts,
                                 holders: holders, info: info)
        }

        guard var image = try list().first(where: { $0.imagePath == imagePath }) else { return }
        guard let device = detachTarget(of: image) else {
            throw failure("no disk device in hdiutil info", image: image)
        }

        /// Our image as attached now, or nil if it is gone. Throws if `device` is no longer its own.
        func recheck() throws -> AttachedImage? {
            let images = try list()
            let mine = images.first { $0.imagePath == imagePath }
            if let mine, mine.devEntries.contains(device) { return mine }
            guard let mine else { return nil }
            let owner = images.first { $0.devEntries.contains(device) }?.imagePath ?? "no image"
            throw failure("\(device) now belongs to \(owner), not this image; stopped without detaching",
                          image: mine)
        }

        /// Runs one command on `device` after confirming it is still ours. Returns whether the image
        /// is gone.
        func attempt(_ tool: String, _ arguments: [String]) throws -> Bool {
            guard let now = try recheck() else { return true }
            image = now
            let result = try tools.run([tool] + arguments)
            let line = "\((tool as NSString).lastPathComponent) \(arguments.joined(separator: " ")): exit \(result.status)"
            let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            attempts.append(stderr.isEmpty ? line : "\(line): \(stderr)")
            if result.status != 0 {
                if holders.isEmpty { holders = whatHolds(image, tools: tools) }
                return false
            }
            return try recheck() == nil
        }

        func detached() {
            guard attempts.count > 1 else { return }
            var report = "agentundo tests: detached \(imagePath) after \(attempts.count) attempts\n"
            report += attempts.map { "  " + $0 + "\n" }.joined()
            report += holders.map { "  holder: " + $0 + "\n" }.joined()
            FileHandle.standardError.write(Data(report.utf8))
        }

        for round in 0..<3 {
            if try attempt(diskutilPath, ["eject", device]) { return detached() }
            if round < 2 { tools.pause(0.5) }
        }
        if try attempt(diskutilPath, ["eject", "force", device]) { return detached() }
        if try attempt(diskutilPath, ["unmountDisk", "force", device]) { return detached() }
        if try attempt(diskutilPath, ["eject", "force", device]) { return detached() }
        for _ in 0..<releaseAttempts {
            tools.pause(releasePause)
            if try attempt(diskutilPath, ["eject", "force", device]) { return detached() }
        }
        throw failure("still attached after every attempt", image: image)
    }

    /// Processes with files open on the image's volume (`lsof <mount point>` lists every open file
    /// on that file system) or with its device nodes open (which keeps an unmounted disk from
    /// ejecting). Never throws: diagnostics must not hide the real error.
    static func whatHolds(_ image: AttachedImage, tools: DetachTools) -> [String] {
        let targets = image.mountPoints + image.devEntries
        let label = targets.joined(separator: " ")
        guard !targets.isEmpty else { return ["(no mount point or device to check)"] }
        guard let result = try? tools.run([lsofPath, "-n", "-P", "-w", "+c", "0"] + targets) else {
            return ["\(label): lsof could not run"]
        }
        let lines = result.stdout.split(separator: "\n").map(String.init)
        // lsof exits 1 when nothing is open.
        return lines.isEmpty ? ["\(label): nothing open (lsof exit \(result.status))"] : lines
    }

    private static func runOrThrow(_ tools: DetachTools, _ command: [String]) throws -> Data {
        let result = try tools.run(command)
        guard result.status == 0 else {
            throw Failure(arguments: Array(command.dropFirst()), status: result.status, stderr: result.stderr)
        }
        return Data(result.stdout.utf8)
    }
}

/// Resolves symlinks (for example /var -> /private/var) so paths from hdiutil and from
/// FileManager compare equal. Paths that do not exist are returned standardized.
func canonicalPath(_ path: String) -> String {
    guard let resolved = realpath(path, nil) else {
        return (path as NSString).standardizingPath
    }
    defer { free(resolved) }
    return String(cString: resolved)
}
