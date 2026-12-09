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

    /// Runs hdiutil and returns its standard output. Only call inside `perform`.
    @discardableResult
    static func runBlocking(_ arguments: [String]) throws -> Data {
        assertOnQueue()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let output = out.fileHandleForReading.readDataToEndOfFile()
        let errors = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(arguments: arguments, status: process.terminationStatus,
                          stderr: String(decoding: errors, as: UTF8.self))
        }
        return output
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

    /// Detaches, retrying, then forcing. Returns whether the image is gone. Throws if hdiutil info
    /// cannot tell. Only call inside `perform`.
    static func detachBlocking(mountPoint: String, imagePath: String) throws -> Bool {
        for attempt in 0..<3 {
            _ = try? runBlocking(["detach", mountPoint, "-quiet"])
            if try !isAttachedBlocking(imagePath: imagePath) { return true }
            if attempt < 2 { usleep(500_000) }
        }
        _ = try? runBlocking(["detach", mountPoint, "-force", "-quiet"])
        return try !isAttachedBlocking(imagePath: imagePath)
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
