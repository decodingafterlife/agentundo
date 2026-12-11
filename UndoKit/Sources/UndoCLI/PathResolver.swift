import Darwin

/// Turns what the user typed into the absolute path sent to the agent. Darwin calls on `String`s
/// only: `URL` and `FileManager` change how names are encoded, and a restore must name the exact
/// bytes.
struct PathResolver {
    var currentDirectory: String
    var home: String

    /// `~`, `~/…` and relative paths made absolute; `.` and empty components dropped. `~user` is
    /// refused.
    func absolute(_ typed: String) throws(CLIError) -> String {
        guard !typed.isEmpty else { throw .usage("an empty path") }
        var path = typed
        if path == "~" {
            path = home
        } else if path.hasPrefix("~/") {
            path = home + path.dropFirst()
        } else if path.hasPrefix("~") {
            throw .usage("\(typed): only ~ for your own home folder is understood")
        }
        if !path.hasPrefix("/") { path = currentDirectory + "/" + path }
        let components = path.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }
        return "/" + components.joined(separator: "/")
    }

    /// A folder that must exist (watch, checkpoint, timeline): symlinks and `..` resolved to the
    /// real folder with `realpath`.
    func existing(_ typed: String) throws(CLIError) -> String {
        let path = try absolute(typed)
        guard let real = realpath(path, nil) else {
            let code = errno
            throw CLIError(exit: code == ENOENT || code == ENOTDIR ? .refused : .failure, code: "path",
                           message: "\(typed): \(String(cString: strerror(code)))")
        }
        defer { free(real) }
        return String(cString: real)
    }

    /// A path that may no longer exist (restore, unwatch of a folder that is gone): the deepest
    /// existing folder above it is resolved with `realpath`; the rest is kept as typed, and the last
    /// component is never followed (restoring a symlink restores the link). `..` in the part that
    /// does not exist is refused.
    func maybeMissing(_ typed: String) throws(CLIError) -> String {
        let path = try absolute(typed)
        var components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if let last = components.last, last == ".." {
            // Names a directory above: resolve it whole.
            return try existing(path)
        }
        guard !components.isEmpty else { return "/" }
        let last = components.removeLast()
        for depth in stride(from: components.count, through: 0, by: -1) {
            let prefix = "/" + components[0..<depth].joined(separator: "/")
            guard let real = realpath(prefix, nil) else { continue }
            defer { free(real) }
            let rest = Array(components[depth...]) + [last]
            if rest.contains("..") {
                throw .usage("\(typed): '..' below a folder that does not exist cannot be resolved")
            }
            let base = String(cString: real)
            return (base == "/" ? "" : base) + "/" + rest.joined(separator: "/")
        }
        throw .usage("\(typed): no part of this path exists")
    }
}
