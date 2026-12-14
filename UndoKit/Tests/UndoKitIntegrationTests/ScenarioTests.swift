import Darwin
import Foundation
import Testing
@testable import UndoCLI
import UndoIPC
@testable import UndoKit
import UndoTestSupport

// End-to-end scenarios on a test volume through the real engine with real FSEvents: what agents,
// git, package managers and editors do to a project. Each ends with a restore compared, item by
// item (contents, modes, flags, dates, xattrs, link targets, exact names), with a digest taken when
// the checkpoint was made.

/// Creates (or replaces) a file with `bytes` and `mode`.
func makeFile(_ path: String, _ bytes: [UInt8], mode: mode_t = 0o644) throws {
    let descriptor = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, mode)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(descriptor) }
    let written = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
    guard written == bytes.count, fchmod(descriptor, mode) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

func makeFile(_ path: String, _ text: String, mode: mode_t = 0o644) throws {
    try makeFile(path, Array(text.utf8), mode: mode)
}

func makeDirectory(_ path: String, mode: mode_t = 0o755) throws {
    guard mkdir(path, mode) == 0 || errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

/// Removes a tree with Darwin calls (no `FileManager`, which would change names' bytes).
func removeTree(_ path: String) throws {
    var info = stat()
    guard lstat(path, &info) == 0 else { return }
    if info.st_mode & S_IFMT == S_IFDIR {
        guard let stream = opendir(path) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self) }
            if name != "." && name != ".." { names.append(name) }
        }
        closedir(stream)
        for name in names { try removeTree(path + "/" + name) }
        guard rmdir(path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    } else {
        guard unlink(path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

/// A project tree of `files` files under `root`: nested folders, sizes up to 4 KB, a mix of modes,
/// symlinks (relative, dangling, to a folder), extended attributes on files and a folder, set dates,
/// an empty folder and names with accents and spaces.
func buildProject(_ root: String, files: Int, seed: UInt64) throws {
    var random = SeededGenerator(seed: seed)
    try makeDirectory(root)
    let folders = max(1, files / 50)
    for folder in 0..<folders {
        let directory = root + (folder % 3 == 0 ? "/mod\(folder)" : "/mod\(folder % 3)/sub\(folder)")
        try makeDirectory(root + "/mod\(folder % 3)")
        try makeDirectory(directory)
    }
    try makeDirectory(root + "/empty")
    try makeDirectory(root + "/caf\u{E9} folder")
    for index in 0..<files {
        let folder = index % folders
        let directory = root + (folder % 3 == 0 ? "/mod\(folder)" : "/mod\(folder % 3)/sub\(folder)")
        let name = index % 97 == 0 ? "/caf\u{E9} \(index).txt" : "/file\(index).\(random.pick(["swift", "md", "json", "txt"]))"
        let mode: mode_t = random.pick([0o644, 0o644, 0o600, 0o755, 0o444])
        let path = directory + name
        try makeFile(path, random.bytes(random.below(4_097)), mode: 0o644)
        if index % 10 == 0 {
            let value = random.bytes(16)
            guard setxattr(path, "com.example.tag", value, value.count, 0, XATTR_NOFOLLOW) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        if index % 25 == 0 {
            var times = [timespec(tv_sec: 1_600_000_000 + index, tv_nsec: 123_456_789),
                         timespec(tv_sec: 1_600_000_000 + index, tv_nsec: 987_654_321)]
            guard utimensat(AT_FDCWD, path, &times, AT_SYMLINK_NOFOLLOW) == 0 else { throw POSIXError(.EIO) }
        }
        if index % 50 == 0 { _ = symlink("." + name, directory + "/link\(index)") }
        // Last: a read-only file takes no more xattrs.
        guard chmod(path, mode) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    _ = symlink("does-not-exist", root + "/dangling")
    _ = symlink("mod0", root + "/to-folder")
    guard setxattr(root + "/mod1", "com.example.folder", "f", 1, 0, XATTR_NOFOLLOW) == 0 else { throw POSIXError(.EIO) }
    try makeFile(root + "/caf\u{E9} folder/read me.md", "accents and spaces")
}

/// Runs the CLI as a shell would, over XPC to the engine.
private func cli(_ arguments: [String], _ client: AgentClient, in directory: String = "/") async -> (Int32, CapturedOutput) {
    let output = CapturedOutput()
    let code = await CLI.run(arguments, context: output.context(currentDirectory: directory), agent: client)
    return (code, output)
}

/// git with no user or system configuration and no background maintenance.
private func git(_ arguments: [String], in directory: String, home: String) async throws -> String {
    let environment = ["HOME": home, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                       "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.invalid",
                       "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.invalid"]
    let result = try await runTool("/usr/bin/git", ["-c", "gc.auto=0", "-c", "maintenance.auto=false",
                                                    "-c", "core.fsmonitor=false"] + arguments,
                                   in: directory, environment: environment)
    guard result.status == 0 else { throw ScenarioFailure("git \(arguments.joined(separator: " ")): \(result.output)") }
    return result.output
}

private func countEntries(_ journal: Journal, where condition: String) async throws -> Int {
    try await journal.withReader { try Int.fetchOne($0, sql: "SELECT count(*) FROM entries WHERE \(condition)") ?? 0 }
}

@Suite("End-to-end scenarios", .temporaryAPFSVolume(sizeMegabytes: 600), .timeLimit(.minutes(5)))
struct ScenarioTests {
    @Test("an agent's rm -rf of a folder of files (1,000 on push, 10,000 nightly), through the CLI over XPC: the restore brings back every file, folder, link, mode, date and xattr",
          .safety("M03", "R3", "R5"))
    func agentRemovesFolder() async throws {
        let files = try SafetyLevel.current().pick(push: 1_000, nightly: 10_000)
        let scenario = try await ScenarioEngine(named: "project")
        let src = scenario.path("src")
        try await offPool { try buildProject(src, files: files, seed: 1) }
        try makeFile(scenario.path("README.md"), "kept")
        let server = EngineListener(engine: scenario.engine)
        let client = AgentClient(endpoint: server.listener.endpoint)

        var (code, output) = await cli(["watch", scenario.folder], client)
        #expect(code == 0, "\(output.err)")
        let before = try await scenario.digest()
        (code, output) = await cli(["checkpoint", scenario.folder, "--label", "before: rm -rf src", "--json"], client)
        #expect(code == 0, "\(output.err)")
        let checkpoint = try #require(try output.result()["id"] as? Int64)

        let rm = try await runTool("/bin/rm", ["-rf", "src"], in: scenario.folder)
        #expect(rm.status == 0, "\(rm.output)")
        #expect(access(src, F_OK) != 0)

        (code, output) = await cli(["restore", src, "--at", "checkpoint:\(checkpoint)", "--yes", "--json"], client)
        #expect(code == 0, "\(output.out) \(output.err)")
        let differences = try await scenario.digest().differences(from: before)
        #expect(differences.isEmpty, "\(differences.joined(separator: "\n"))")
        try await scenario.expectHistoryMatchesDisk()
        await scenario.stop()
    }

    @Test("git commit, checkout and reset --hard: restoring to each checkpoint brings back the working tree and .git, and git still works")
    func gitCheckoutAndReset() async throws {
        let scenario = try await ScenarioEngine(named: "repo")
        let home = try realPath(try scenario.volume.makeScratchDirectory(named: "home").path)
        let repo = scenario.folder
        try await offPool { try buildProject(repo + "/src", files: 200, seed: 2) }
        try makeFile(repo + "/README.md", "# repo\n")
        _ = try await git(["init", "-q", "-b", "main"], in: repo, home: home)
        _ = try await git(["add", "-A"], in: repo, home: home)
        _ = try await git(["commit", "-qm", "one"], in: repo, home: home)
        try await scenario.watch()

        try makeFile(repo + "/README.md", "# repo\n\nsecond\n")
        try makeFile(repo + "/src/added.swift", "let added = 1\n")
        _ = try await git(["rm", "-q", "-r", "src/mod0"], in: repo, home: home)
        _ = try await git(["add", "-A"], in: repo, home: home)
        _ = try await git(["commit", "-qm", "two"], in: repo, home: home)
        _ = try await git(["checkout", "-q", "-b", "feature"], in: repo, home: home)
        _ = try await git(["mv", "src/mod1", "src/renamed"], in: repo, home: home)
        try makeFile(repo + "/src/feature.swift", "let feature = true\n")
        _ = try await git(["add", "-A"], in: repo, home: home)
        _ = try await git(["commit", "-qm", "three"], in: repo, home: home)
        let onFeature = try await scenario.checkpoint("on feature")

        _ = try await git(["checkout", "-q", "main"], in: repo, home: home)
        let onMain = try await scenario.checkpoint("back on main")
        #expect(onMain.digest != onFeature.digest)

        try makeFile(repo + "/README.md", "uncommitted work\n")
        try makeFile(repo + "/src/scratch.swift", "untracked\n")
        _ = try await git(["reset", "-q", "--hard", "HEAD~1"], in: repo, home: home)
        let afterReset = try await scenario.checkpoint("after reset --hard")

        try await scenario.expectRestored(to: onFeature)
        #expect(try await git(["rev-parse", "--abbrev-ref", "HEAD"], in: repo, home: home) == "feature\n")
        #expect(try await git(["status", "--porcelain"], in: repo, home: home) == "")
        // git status refreshed .git/index after the restore, so the undo goes back to this state.
        let beforeSecondRestore = try await scenario.digest()
        let restore = try await scenario.expectRestored(to: onMain)
        try await scenario.expectUndone(restore, back: beforeSecondRestore)
        #expect(try await git(["log", "--format=%s"], in: repo, home: home) == "three\ntwo\none\n")
        try await scenario.expectRestored(to: afterReset)
        #expect(try await git(["log", "--format=%s"], in: repo, home: home) == "one\n")
        try await scenario.expectHistoryMatchesDisk()
        await scenario.stop()
    }

    @Test("an npm-style install: thousands of files staged and moved into place, an ignored node_modules and a rebuilt output folder; each new file is copied once, node_modules never, and the restore leaves node_modules alone",
          .safety("M07", "R10"))
    func packageInstallChurn() async throws {
        let count = try SafetyLevel.current().pick(push: 5_000, nightly: 20_000)
        let scenario = try await ScenarioEngine(named: "app", options: TreeDigest.Options(exclude: { $0 == "node_modules" }))
        let root = scenario.folder
        try makeFile(root + "/package.json", #"{"name":"app"}"#)
        try makeFile(root + "/package-lock.json", #"{"lockfileVersion":3}"#)
        try await offPool {
            try makeDirectory(root + "/node_modules")
            try makeDirectory(root + "/build-out")
            for index in 0..<100 { try makeFile(root + "/build-out/chunk\(index).js", "old \(index)") }
        }
        try await scenario.watch()
        let before = try await scenario.checkpoint("before install")

        let start = ContinuousClock.now
        try await offPool {
            // npm: packages written into a staging folder, then each moved into node_modules.
            try makeDirectory(root + "/node_modules/.staging")
            for package in 0..<(count / 50) {
                let staged = root + "/node_modules/.staging/pkg\(package)"
                try makeDirectory(staged)
                for file in 0..<50 { try makeFile(staged + "/f\(file).js", "module \(package) \(file)") }
                guard rename(staged, root + "/node_modules/pkg\(package)") == 0 else { throw POSIXError(.EIO) }
            }
            try removeTree(root + "/node_modules/.staging")
            try makeFile(root + "/package-lock.json", #"{"lockfileVersion":3,"packages":{}}"#)
            // A build tool: the new output written next to the old one, swapped in, the old removed.
            try makeDirectory(root + "/build-out.tmp")
            for index in 0..<count { try makeFile(root + "/build-out.tmp/chunk\(index).js", "new \(index)") }
            guard rename(root + "/build-out", root + "/build-out.old") == 0,
                  rename(root + "/build-out.tmp", root + "/build-out") == 0 else { throw POSIXError(.EIO) }
            try removeTree(root + "/build-out.old")
        }
        print("scenario churn: \(2 * count) files written and moved in \(ContinuousClock.now - start)")
        let after = try await scenario.checkpoint("after install")
        try await scenario.expectHistoryMatchesDisk()

        let journal = try #require(await scenario.engine.currentJournal)
        #expect(try await countEntries(journal, where: "rel_path LIKE 'node_modules%'") == 0)
        var random = SeededGenerator(seed: 3)
        for _ in 0..<50 {
            let path = "build-out/chunk\(random.int(in: 100...(count - 1))).js"
            #expect(try await journal.history(of: path).count == 1, "\(path) copied more than once or never")
        }
        let installed = try await offPool { try TreeDigest.of(root + "/node_modules") }
        try await scenario.expectRestored(to: before)
        #expect(try await offPool { try TreeDigest.of(root + "/node_modules") } == installed, "the restore touched node_modules")
        #expect(after.digest != before.digest)
        await scenario.stop()
    }

    @Test("editor saves (rename over, exchange, rewrite in place, backup and rewrite) are new versions, never renames; each saved version restores exactly",
          .safety("M13"))
    func editorSaves() async throws {
        let scenario = try await ScenarioEngine(named: "docs")
        let names = ["atomic.txt", "swapped.txt", "inplace.txt", "backup.txt"]
        for name in names {
            try makeFile(scenario.path(name), "\(name) v1\n", mode: 0o640)
            _ = setxattr(scenario.path(name), "com.example.editor", "1", 1, 0, XATTR_NOFOLLOW)
        }
        try await scenario.watch()

        func save(_ version: Int) throws {
            let text = { (name: String) in Array("\(name) v\(version)\n".utf8) }
            // Write a temporary file, then rename it over the original.
            try makeFile(scenario.path(".atomic.txt.sb-\(version)"), text("atomic.txt"), mode: 0o640)
            guard rename(scenario.path(".atomic.txt.sb-\(version)"), scenario.path("atomic.txt")) == 0 else { throw POSIXError(.EIO) }
            // Exchange the new file with the original, then delete the old one.
            try makeFile(scenario.path("swapped.txt.new"), text("swapped.txt"), mode: 0o640)
            guard renamex_np(scenario.path("swapped.txt.new"), scenario.path("swapped.txt"), UInt32(RENAME_SWAP)) == 0,
                  unlink(scenario.path("swapped.txt.new")) == 0 else { throw POSIXError(.EIO) }
            // Truncate and rewrite the same file.
            try makeFile(scenario.path("inplace.txt"), text("inplace.txt"), mode: 0o640)
            // Keep a backup under another name, write a new file, delete the backup.
            guard rename(scenario.path("backup.txt"), scenario.path("backup.txt~")) == 0 else { throw POSIXError(.EIO) }
            try makeFile(scenario.path("backup.txt"), text("backup.txt"), mode: 0o640)
            guard unlink(scenario.path("backup.txt~")) == 0 else { throw POSIXError(.EIO) }
        }
        let v1 = try await scenario.checkpoint("v1")
        try save(2)
        let v2 = try await scenario.checkpoint("v2")
        try save(3)
        _ = try await scenario.checkpoint("v3")

        let journal = try #require(await scenario.engine.currentJournal)
        for name in names {
            let entries = try await journal.history(of: name)
            #expect(entries.allSatisfy { $0.movedFrom == nil && $0.movedTo == nil }, "\(name) taken for a rename")
        }
        try await scenario.expectHistoryMatchesDisk()
        try await scenario.expectRestored(to: v1)
        let restore = try await scenario.expectRestored(to: v2)
        try await scenario.expectUndone(restore, back: v1.digest)
        await scenario.stop()
    }

    @Test("a mass rename (.js files to .ts, 2,000 on push and 10,000 nightly, then their folder) is recorded as renames, and the restore brings back the old names exactly",
          .safety("M12"))
    func massRename() async throws {
        let count = try SafetyLevel.current().pick(push: 2_000, nightly: 10_000)
        let scenario = try await ScenarioEngine(named: "web")
        let root = scenario.folder
        try await offPool {
            try makeDirectory(root + "/lib")
            for index in 0..<count {
                try makeDirectory(root + "/lib/d\(index % 20)")
                try makeFile(root + "/lib/d\(index % 20)/m\(index).js", "export const m\(index) = \(index)\n")
            }
        }
        try await scenario.watch()
        let before = try await scenario.checkpoint("before rename")

        try await offPool {
            for index in 0..<count {
                let directory = root + "/lib/d\(index % 20)"
                guard rename(directory + "/m\(index).js", directory + "/m\(index).ts") == 0 else { throw POSIXError(.EIO) }
            }
        }
        _ = try await scenario.checkpoint("files renamed")
        guard rename(root + "/lib", root + "/src") == 0 else { throw POSIXError(.EIO) }
        let after = try await scenario.checkpoint("folder renamed")

        let journal = try #require(await scenario.engine.currentJournal)
        var random = SeededGenerator(seed: 4)
        for _ in 0..<20 {
            let index = random.below(count)
            let newest = try #require(try await journal.history(of: "src/d\(index % 20)/m\(index).ts").last)
            #expect(newest.movedFrom == "lib/d\(index % 20)/m\(index).ts", "src/d\(index % 20)/m\(index).ts")
            let renamed = try #require(try await journal.history(of: "lib/d\(index % 20)/m\(index).ts").first)
            #expect(renamed.movedFrom == "lib/d\(index % 20)/m\(index).js")
        }
        try await scenario.expectHistoryMatchesDisk()
        let restore = try await scenario.expectRestored(to: before)
        try await scenario.expectUndone(restore, back: after.digest)
        await scenario.stop()
    }

    @Test("restore, undo, and undo of the undo, then a restore of one folder to another time: each lands exactly on the state it names",
          .safety("R3", "M34", "M36", "M47"))
    func restoreThenUndo() async throws {
        let scenario = try await ScenarioEngine(named: "work")
        try await offPool { try buildProject(scenario.path("src"), files: 300, seed: 5) }
        try makeDirectory(scenario.path("docs"))
        try makeFile(scenario.path("docs/guide.md"), "guide v1")
        try makeFile(scenario.path("notes.txt"), "notes v1")
        try await scenario.watch()
        let t1 = try await scenario.checkpoint("t1")

        try makeFile(scenario.path("docs/guide.md"), "guide v2")
        try makeFile(scenario.path("docs/new.md"), "new in t2")
        try removeTree(scenario.path("src/mod0"))
        try removeTree(scenario.path("notes.txt"))
        try makeDirectory(scenario.path("notes.txt"))  // a file that became a folder
        try makeFile(scenario.path("notes.txt/inside.txt"), "inside")
        let t2 = try await scenario.checkpoint("t2")

        try makeFile(scenario.path("docs/guide.md"), "guide v3")
        try makeFile(scenario.path("src/late.swift"), "late")
        let t3 = try await scenario.checkpoint("t3")

        let toT1 = try await scenario.expectRestored(to: t1)
        let undo = try await scenario.restore(to: .beforeRestore(toT1.beforeSnapshotID))
        #expect(undo.isComplete, "\(undo.notRestored)")
        #expect(try await scenario.digest().differences(from: t3.digest).isEmpty)
        let redo = try await scenario.restore(to: .beforeRestore(undo.beforeSnapshotID))
        #expect(redo.isComplete, "\(redo.notRestored)")
        #expect(try await scenario.digest().differences(from: t1.digest).isEmpty)

        // Only docs goes back to t2; everything else stays at t1.
        let docs = try await scenario.restore(to: .snapshot(t2.snapshot.id), paths: ["docs"])
        #expect(docs.isComplete, "\(docs.notRestored)")
        let expected = TreeDigest(items: t1.digest.filter { !$0.hasPrefix("docs") }.items
            .merging(t2.digest.filter { $0.hasPrefix("docs") }.items) { $1 })
        let differences = try await scenario.digest().differences(from: expected)
        #expect(differences.isEmpty, "\(differences.joined(separator: "\n"))")
        try await scenario.expectHistoryMatchesDisk()
        await scenario.stop()
    }
}
