import CryptoKit
import Darwin
import Foundation

/// Everything a restore must bring back for each item below a folder: kind, contents (SHA-256),
/// symlink target, mode, flags, modification and creation dates to the nanosecond, and extended
/// attributes. Names are read from the directory as bytes and kept exactly (never through
/// `FileManager`, which would normalize them). Folder dates are left out by default: a restore's
/// own changes inside a folder change them. Never follows symlinks.
public struct TreeDigest: Equatable, Sendable {
    public enum Kind: String, Sendable { case file, directory, symlink, other }

    public struct Item: Equatable, Sendable, CustomStringConvertible {
        public var kind: Kind
        /// SHA-256 of a file's contents.
        public var contents: String?
        public var linkTarget: String?
        public var mode: UInt16
        public var flags: UInt32
        /// Seconds and nanoseconds; nil where dates are not compared.
        public var modified: [Int]?
        public var created: [Int]?
        /// Name to SHA-256 of the value.
        public var xattrs: [String: String]

        public var description: String {
            var parts = [kind.rawValue, String(mode, radix: 8)]
            if let contents { parts.append(String(contents.prefix(12))) }
            if let linkTarget { parts.append("-> \(linkTarget)") }
            if flags != 0 { parts.append("flags \(String(flags, radix: 16))") }
            if let modified { parts.append("m \(modified[0]).\(modified[1])") }
            if let created { parts.append("b \(created[0]).\(created[1])") }
            if !xattrs.isEmpty { parts.append("xattrs \(xattrs.keys.sorted())") }
            return parts.joined(separator: " ")
        }
    }

    public struct Options: Sendable {
        /// Compare folders' modification and creation dates too.
        public var folderDates = false
        /// Relative paths left out, with everything below them.
        public var exclude: @Sendable (String) -> Bool = { _ in false }

        public init(folderDates: Bool = false, exclude: @escaping @Sendable (String) -> Bool = { _ in false }) {
            self.folderDates = folderDates
            self.exclude = exclude
        }
    }

    /// By byte-exact key (see `key(_:)`), not by relative path: Swift compares strings by canonical
    /// equivalence, so a path keyed as is would make a name in another Unicode form look unchanged.
    public var items: [String: Item]

    public init(items: [String: Item]) { self.items = items }

    /// The key of a relative path: its UTF-8 bytes, with every byte outside printable ASCII and every
    /// `%` written as `%XX`. Two keys are equal exactly when the names' bytes are.
    public static func key(_ relativePath: String) -> String {
        var result = ""
        for byte in relativePath.utf8 {
            if byte >= 0x20 && byte < 0x7F && byte != UInt8(ascii: "%") {
                result.unicodeScalars.append(Unicode.Scalar(byte))
            } else {
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }

    public subscript(_ relativePath: String) -> Item? { items[Self.key(relativePath)] }

    /// Reads the tree below `root` (not `root` itself). Blocking: call it off the concurrency pool.
    public static func of(_ root: String, options: Options = Options()) throws -> TreeDigest {
        var items: [String: Item] = [:]
        try walk(root, relative: "", options: options, into: &items)
        return TreeDigest(items: items)
    }

    /// One item, as `of` describes it (never followed). Blocking.
    public static func item(at path: String, options: Options = Options()) throws -> Item {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw Failure(call: "lstat", path: path, code: errno) }
        return try describe(path, info, options: options)
    }

    /// Only the items whose key passes `include`.
    public func filter(_ include: (String) -> Bool) -> TreeDigest {
        TreeDigest(items: items.filter { include($0.key) })
    }

    /// What differs from `expected`, one line per key (at most `limit`), for a failure message.
    public func differences(from expected: TreeDigest, limit: Int = 25) -> [String] {
        var lines: [String] = []
        for path in Set(items.keys).union(expected.items.keys).sorted() {
            let actual = items[path], wanted = expected.items[path]
            guard actual != wanted else { continue }
            switch (wanted, actual) {
            case (nil, let actual?): lines.append("+ \(path): \(actual)")
            case (let wanted?, nil): lines.append("- \(path): \(wanted)")
            case (let wanted?, let actual?): lines.append("~ \(path): expected \(wanted), found \(actual)")
            default: break
            }
        }
        return lines.count > limit ? Array(lines.prefix(limit)) + ["... and \(lines.count - limit) more"] : lines
    }

    struct Failure: Error, CustomStringConvertible {
        var call: String
        var path: String
        var code: Int32
        var description: String { "\(call) \(path): \(String(cString: strerror(code)))" }
    }

    private static func walk(_ directory: String, relative: String, options: Options, into items: inout [String: Item]) throws {
        guard let stream = opendir(directory) else { throw Failure(call: "opendir", path: directory, code: errno) }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != "." && name != ".." { names.append(name) }
        }
        for name in names {
            let path = directory + "/" + name
            let key = relative.isEmpty ? name : relative + "/" + name
            if options.exclude(key) { continue }
            var info = stat()
            guard lstat(path, &info) == 0 else { throw Failure(call: "lstat", path: path, code: errno) }
            let item = try describe(path, info, options: options)
            items[Self.key(key)] = item
            if item.kind == .directory { try walk(path, relative: key, options: options, into: &items) }
        }
    }

    private static func describe(_ path: String, _ info: stat, options: Options) throws -> Item {
        let format = info.st_mode & S_IFMT
        let kind: Kind = format == S_IFREG ? .file : format == S_IFDIR ? .directory : format == S_IFLNK ? .symlink : .other
        let dates = kind == .file || (kind == .directory && options.folderDates)
        return Item(
            kind: kind,
            contents: kind == .file ? try hash(path) : nil,
            linkTarget: kind == .symlink ? try readLink(path) : nil,
            // A symlink's own mode and dates are not part of what a restore promises.
            mode: kind == .symlink ? 0 : UInt16(info.st_mode & 0o7777),
            flags: kind == .symlink ? 0 : info.st_flags,
            modified: dates ? [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec] : nil,
            created: dates ? [info.st_birthtimespec.tv_sec, info.st_birthtimespec.tv_nsec] : nil,
            xattrs: kind == .symlink ? [:] : try extendedAttributes(path))
    }

    private static func hash(_ path: String) throws -> String {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure(call: "open", path: path, code: errno) }
        defer { close(descriptor) }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 { throw Failure(call: "read", path: path, code: errno) }
            if count == 0 { break }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(count))) }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func readLink(_ path: String) throws -> String {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = buffer.withUnsafeMutableBytes { readlink(path, $0.baseAddress!.assumingMemoryBound(to: CChar.self), $0.count - 1) }
        guard length >= 0 else { throw Failure(call: "readlink", path: path, code: errno) }
        return String(decoding: buffer.prefix(length), as: UTF8.self)
    }

    private static func extendedAttributes(_ path: String) throws -> [String: String] {
        let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        guard size >= 0 else { throw Failure(call: "listxattr", path: path, code: errno) }
        guard size > 0 else { return [:] }
        var names = [CChar](repeating: 0, count: size)
        guard listxattr(path, &names, size, XATTR_NOFOLLOW) >= 0 else { throw Failure(call: "listxattr", path: path, code: errno) }
        var result: [String: String] = [:]
        for name in names.split(separator: 0).map({ String(decoding: $0.map { UInt8(bitPattern: $0) }, as: UTF8.self) }) {
            let length = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
            guard length >= 0 else { throw Failure(call: "getxattr \(name)", path: path, code: errno) }
            var value = [UInt8](repeating: 0, count: length)
            guard getxattr(path, name, &value, length, 0, XATTR_NOFOLLOW) >= 0 else {
                throw Failure(call: "getxattr \(name)", path: path, code: errno)
            }
            result[name] = SHA256.hash(data: value).map { String(format: "%02x", $0) }.joined()
        }
        return result
    }
}
