import Darwin
import Foundation
import UndoIPC

/// `doctor`'s checks of the Claude Code hook: whether the installed hook runs this app's
/// `agentundo`, and whether recent Claude Code sessions sent it any events.
enum ClaudeHookHealth {
    static let hookCheckName = "Claude Code hook settings"
    static let sessionCheckName = "Claude Code sessions"
    /// How far back the session check looks.
    static let sessionWindow: TimeInterval = 24 * 3600
    /// Transcripts written this recently are left alone: the session's first hook may still be on
    /// its way to the agent.
    static let sessionGrace: TimeInterval = 120

    /// Whether the hook is installed as `hooks install` would install it now.
    enum Installation: Equatable {
        /// Our handler runs `current` for every one of our events, and hooks are not disabled.
        case current
        /// This agentundo is not inside AgentUndo.app, so the right path is not known.
        case unknownCurrentPath
        case notInstalled
        case problem
    }

    /// Checks the settings file: our handler for each of our events, naming `current` (this app's
    /// `Contents/Helpers/agentundo`, nil when this copy is not inside the app), and no
    /// `disableAllHooks`.
    static func hookCheck(settingsPath: String, settings: Result<ClaudeJSON?, ClaudeSettingsFile.Problem>,
                          current: String?, shown: (String) -> String) -> (DoctorCheck, Installation) {
        let install = "agentundo hooks install claude-code"
        let root: ClaudeJSON
        switch settings {
        case .failure(let problem):
            return (DoctorCheck(name: hookCheckName, ok: false, detail: "cannot read \(shown(settingsPath)): \(problem)"), .problem)
        case .success(nil):
            return (DoctorCheck(name: hookCheckName, ok: true, detail: "the hook is not installed (\(shown(settingsPath)) does not exist); to install it: \(install)",
                                warning: true), .notInstalled)
        case .success(let value?):
            root = value
        }
        let byEvent = ClaudeHookSettings.executablesByEvent(in: root)
        let installed = byEvent.flatMap(\.paths)
        if installed.isEmpty {
            return (DoctorCheck(name: hookCheckName, ok: true, detail: "the hook is not installed in \(shown(settingsPath)); to install it: \(install)",
                                warning: true), .notInstalled)
        }
        if ClaudeHookSettings.hooksDisabled(root) {
            return (DoctorCheck(name: hookCheckName, ok: false, detail: """
                disableAllHooks is set in \(shown(settingsPath)): Claude Code runs no hooks, so its changes get no checkpoints
                """), .problem)
        }
        guard let current else {
            let paths = Self.unique(installed).map(shown).joined(separator: ", ")
            return (DoctorCheck(name: hookCheckName, ok: true, detail: """
                installed, running \(paths); not compared with the app's copy: this agentundo is not the one inside AgentUndo.app
                """, warning: true), .unknownCurrentPath)
        }
        let others = Self.unique(installed.filter { $0 != current })
        if !others.isEmpty {
            return (DoctorCheck(name: hookCheckName, ok: false, detail: """
                the hook runs \(others.map(shown).joined(separator: ", ")), not this app's \(shown(current)) (was the app moved?): \
                its changes may get no checkpoints. To update it: \(install)
                """), .problem)
        }
        let present = Set(byEvent.filter { !$0.paths.isEmpty }.map(\.event))
        let missing = ClaudeHookSettings.events.map(\.name).filter { !present.contains($0) }
        if !missing.isEmpty {
            return (DoctorCheck(name: hookCheckName, ok: false, detail: """
                the hook is missing for \(missing.joined(separator: ", ")) in \(shown(settingsPath)). To add it again: \(install)
                """), .problem)
        }
        return (DoctorCheck(name: hookCheckName, ok: true, detail: """
            installed for \(ClaudeHookSettings.events.map(\.name).joined(separator: ", ")), running this app's agentundo
            """), .current)
    }

    /// One session transcript: Claude Code names each `<projects>/<project>/<session id>.jsonl`.
    struct Transcript: Equatable {
        var project: String
        var sessionID: String
        var modified: Date
    }

    struct Scan: Equatable {
        var transcripts: [Transcript]
        /// Project folders that could not be opened.
        var unreadable: [String]
    }

    /// Lists session transcripts modified at or after `since`. Reads names and modification times
    /// only: a transcript is never opened, only `fstatat`ed (no symlink is followed). A missing
    /// projects folder is an empty scan; one that cannot be opened throws.
    static func scanTranscripts(projectsDirectory: String, since: Date) throws(POSIXError) -> Scan {
        let projects = open(projectsDirectory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if projects < 0 {
            if errno == ENOENT { return Scan(transcripts: [], unreadable: []) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(projects) }
        var scan = Scan(transcripts: [], unreadable: [])
        for project in try names(in: dup(projects), directoriesOnly: true) {
            let folder = openat(projects, project, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard folder >= 0 else {
                // A name the listing could not type (DT_UNKNOWN) that is not a folder is no project.
                if errno != ENOTDIR, errno != ELOOP { scan.unreadable.append(project) }
                continue
            }
            defer { close(folder) }
            let files: [String]
            do { files = try names(in: dup(folder), directoriesOnly: false) } catch {
                scan.unreadable.append(project)
                continue
            }
            for name in files where name.hasSuffix(".jsonl") {
                let stem = String(name.dropLast(".jsonl".count))
                guard UUID(uuidString: stem) != nil else { continue }
                var info = stat()
                guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0, (info.st_mode & S_IFMT) == S_IFREG else { continue }
                let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                                    + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9)
                if modified >= since {
                    scan.transcripts.append(Transcript(project: project, sessionID: stem.lowercased(), modified: modified))
                }
            }
        }
        return scan
    }

    /// The names in a directory (takes ownership of `descriptor`), without `.` and `..`; with
    /// `directoriesOnly`, only entries listed as directories (or of a type the listing does not give).
    private static func names(in descriptor: Int32, directoriesOnly: Bool) throws(POSIXError) -> [String] {
        guard descriptor >= 0, let directory = fdopendir(descriptor) else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            if descriptor >= 0 { close(descriptor) }
            throw POSIXError(code)
        }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                return names
            }
            if directoriesOnly, entry.pointee.d_type != DT_DIR, entry.pointee.d_type != DT_UNKNOWN { continue }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(decoding: bytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    /// The sessions whose transcripts changed between `since` and `until` and that the agent never
    /// heard of: they ran without sending the hook any event.
    static func sessionsWithoutHooks(_ transcripts: [Transcript], known: Set<String>, since: Date, until: Date) -> [Transcript] {
        transcripts
            .filter { $0.modified >= since && $0.modified <= until && !known.contains($0.sessionID) }
            .sorted { ($0.modified, $0.sessionID) > ($1.modified, $1.sessionID) }
    }

    static func sessionCheck(silent: [Transcript], checked: Int, unreadable: [String], setting: String,
                             when: (Date) -> String, shown: (String) -> String) -> DoctorCheck {
        var notes: [String] = []
        if !unreadable.isEmpty {
            notes.append("\(unreadable.count) project folder(s) could not be read: \(unreadable.prefix(3).map(shown).joined(separator: ", "))")
        }
        guard let newest = silent.first else {
            let base = checked == 0
                ? "no Claude Code session in the last 24 hours"
                : "every Claude Code session in the last 24 hours sent hook events (\(checked))"
            return DoctorCheck(name: sessionCheckName, ok: true, detail: ([base] + notes).joined(separator: "; "), warning: !notes.isEmpty)
        }
        let count = silent.count == 1 ? "1 Claude Code session" : "\(silent.count) Claude Code sessions"
        let detail = """
            \(count) in the last 24 hours sent no hook events, so their changes have no checkpoints (the newest in \
            project folder \(shown(newest.project)), last written \(when(newest.modified))). Claude Code runs no hooks \
            when started with --bare, in a folder whose workspace trust has not been accepted, or when disableAllHooks \
            is set in any of its settings files (user, project, local or managed); a session started before the hook \
            was installed does not run it either. To turn this check off: \(setting)
            """
        return DoctorCheck(name: sessionCheckName, ok: true, detail: ([detail] + notes).joined(separator: "; "), warning: true)
    }

    private static func unique(_ paths: [String]) -> [String] {
        var seen: Set<String> = []
        return paths.filter { seen.insert($0).inserted }
    }
}
