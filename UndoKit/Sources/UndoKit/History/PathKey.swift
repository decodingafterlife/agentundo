import Darwin
import Foundation

/// Paths inside a watched folder, as the history database stores and compares them.
///
/// An entry keeps two forms of its path:
/// - `rel_path`: the name exactly as read from disk (APFS preserves the bytes it was given). Restores
///   write this back, so a name never changes form. Watched names must never pass through
///   `FileManager` or `URL` paths, which convert them to decomposed form: use the Darwin calls with
///   the `String`'s own UTF-8 bytes.
/// - `path_key`: the form used for every comparison, matching how the volume compares names. APFS
///   ignores Unicode normalization on every volume and, unless the volume is case-sensitive, case.
public enum PathKey {
    public enum Problem: Error, Equatable, CustomStringConvertible {
        case empty
        case absolute
        case badComponent(String)
        case containsNUL

        public var description: String {
            switch self {
            case .empty: "empty relative path"
            case .absolute: "relative path starts with /"
            case .badComponent(let path): "relative path has an empty, '.' or '..' component: \(path)"
            case .containsNUL: "relative path contains a NUL character"
            }
        }
    }

    /// Splits a relative path (`a/b/c`) into its components, rejecting anything that could point
    /// outside the folder or name the same item two ways: empty components (`a//b`, a trailing `/`),
    /// `.`, `..`, a leading `/` and NUL.
    public static func components(of relativePath: String) throws -> [Substring] {
        guard !relativePath.isEmpty else { throw Problem.empty }
        guard !relativePath.hasPrefix("/") else { throw Problem.absolute }
        guard !relativePath.utf8.contains(0) else { throw Problem.containsNUL }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        for part in parts where part.isEmpty || part == "." || part == ".." {
            throw Problem.badComponent(relativePath)
        }
        return parts
    }

    /// The comparison key of a valid relative path. Each component is put in canonical decomposed
    /// form (NFD) and, on a case-insensitive volume, case-folded and decomposed again, so `Foo` and
    /// `foo`, or `café` written with a composed or a decomposed `é`, get the same key exactly when
    /// APFS treats them as the same name.
    public static func key(for relativePath: String, caseSensitive: Bool) throws -> String {
        try components(of: relativePath).map { componentKey($0, caseSensitive: caseSensitive) }
            .joined(separator: "/")
    }

    static func componentKey(_ component: Substring, caseSensitive: Bool) -> String {
        let decomposed = String(component).decomposedStringWithCanonicalMapping
        if caseSensitive { return decomposed }
        return decomposed.folding(options: [.caseInsensitive], locale: nil).decomposedStringWithCanonicalMapping
    }

    /// Bounds of the keys of everything below the directory with key `directoryKey`: every key `k`
    /// with `lower <= k < upper` (SQLite compares TEXT byte by byte). `0` is the character after `/`,
    /// so siblings such as `src0` or `src.txt` of a directory `src` fall outside the range.
    public static func descendantRange(ofDirectoryKey directoryKey: String) -> (lower: String, upper: String) {
        (directoryKey + "/", directoryKey + "0")
    }

    /// Whether the volume holding `path` compares names case-sensitively. `path` is a location the
    /// engine chose or the user's folder root, never a name inside a watched folder.
    public static func volumeIsCaseSensitive(atPath path: String) throws -> Bool {
        errno = 0
        let value = pathconf(path, _PC_CASE_SENSITIVE)
        if value == -1 {
            if errno == 0 { return false } // Limit not reported: case-insensitive is the macOS default.
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return value != 0
    }
}
