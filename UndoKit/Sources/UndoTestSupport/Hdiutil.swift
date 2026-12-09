import Darwin
import Foundation

/// Minimal wrapper around /usr/bin/hdiutil for test disk images.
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

    @discardableResult
    static func run(_ arguments: [String]) throws -> Data {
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

    static func plist(_ arguments: [String]) throws -> [String: Any] {
        let data = try run(arguments + ["-plist"])
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw Failure(arguments: arguments, status: 0, stderr: "output is not a dictionary plist")
        }
        return plist
    }

    static func attachedImages() throws -> [AttachedImage] {
        parseInfo(try plist(["info"]))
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
