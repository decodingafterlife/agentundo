import Darwin
import Foundation
import Testing
import UndoIPC
@testable import UndoKit
import UndoTestSupport

// A randomized model test through the real engine with real FSEvents on a test volume. Random
// operations (writes in place and editor-style, appends, deletions, renames over other files,
// case-only and Unicode-form renames, folders created, renamed and removed, kind changes, modes,
// dates, xattrs, symlinks) run on a folder that also holds ignored paths (`node_modules`, `*.tmp`)
// changed by the same random stream. After random rounds a checkpoint is taken with a digest of the
// folder: the digest is the model, what the folder really was. Restores to random checkpoints, of
// the whole folder or one top-level item, must give exactly that state, never touch an ignored path
// (same item, inode and change time), and their undo must give back the state before.
//
// Seeds: fixed on push, new every night (the date picks them, and the run prints them); each
// failure message names the seed. Replay one with UNDO_MODEL_SEED=<seed>, or run
// UNDO_MODEL_SEED_COUNT seeds from it (UNDO_SAFETY_LEVEL picks the number of rounds).

private enum ModelCases {
    static func indices() -> [Int] {
        let environment = ProcessInfo.processInfo.environment
        if let seed = environment["UNDO_MODEL_SEED"], !seed.isEmpty {
            // A bad count runs one seed; the test then fails on it (see `seedCount`).
            return Array(0..<max(1, Int(environment["UNDO_MODEL_SEED_COUNT"] ?? "1") ?? 1))
        }
        return environment["UNDO_SAFETY_LEVEL"] == "nightly" ? Array(0..<8) : Array(0..<2)
    }
}

@Suite("Randomized model", .temporaryAPFSVolume(sizeMegabytes: 400), .timeLimit(.minutes(5)))
struct ModelTests {
    @Test("random changes to files, folders, links, modes, dates and xattrs beside ignored node_modules and *.tmp: each restore to a random checkpoint (whole folder or one item) gives exactly the state then, never touches an ignored path, and its undo gives back the state before",
          .safety("M81", "R3", "R5", "R10"), arguments: ModelCases.indices())
    func randomOperations(index: Int) async throws {
        let level = try SafetyLevel.current()
        let base: UInt64 = level == .push
            ? 0x5EED_0000
            : 0x4E49_0000_0000 + UInt64(Date().timeIntervalSince1970 / 86_400) * 64  // a new set each night
        if let count = ProcessInfo.processInfo.environment["UNDO_MODEL_SEED_COUNT"], Int(count) == nil {
            Issue.record("UNDO_MODEL_SEED_COUNT=\(count) is not a number")
            return
        }
        let seed = try SeededGenerator.seed(fromEnvironment: "UNDO_MODEL_SEED", fallback: base) + UInt64(index)
        print("model seed 0x\(String(seed, radix: 16)) (replay: UNDO_MODEL_SEED=0x\(String(seed, radix: 16)))")
        let model = try await ModelRun(seed: seed, rounds: level.pick(push: 30, nightly: 120))
        try await model.run()
    }
}

/// One seeded run: its own watched folder and engine on the test volume.
private final class ModelRun {
    var random: SeededGenerator
    let rounds: Int
    let scenario: ScenarioEngine
    let seed: UInt64
    var points: [ScenarioEngine.Point] = []
    /// What was done, for failure messages.
    var log: [String] = []
    var step = 0
    /// What the run exercised, printed at the end: a run that restores nothing proves nothing.
    var counts: [String: Int] = [:]

    static let topNames = ["a", "b", "c", "top.txt", "x.js"]
    static let innerFiles = ["f0.txt", "f1.txt", "F1.txt", "caf\u{E9}.txt", "cafe\u{301}.txt", "g.js", "h"]
    static let innerFolders = ["d", "e", "sub"]

    init(seed: UInt64, rounds: Int) async throws {
        self.seed = seed
        self.rounds = rounds
        random = SeededGenerator(seed: seed)
        scenario = try await ScenarioEngine(named: "model-\(String(seed, radix: 16))",
                                            options: TreeDigest.Options(exclude: { ModelRun.isIgnored($0) }))
    }

    /// The default rules ignore every `node_modules` and `*.tmp`.
    static func isIgnored(_ key: String) -> Bool {
        key.split(separator: "/").contains { $0 == "node_modules" || $0.hasSuffix(".tmp") }
    }

    var context: String {
        "seed 0x\(String(seed, radix: 16)), step \(step); last steps:\n  " + log.suffix(25).joined(separator: "\n  ")
    }

    func run() async throws {
        let root = scenario.folder
        try await offPool {
            try makeDirectory(root + "/a")
            try makeFile(root + "/a/f0.txt", "zero")
            try makeFile(root + "/top.txt", "top")
            try makeDirectory(root + "/node_modules")
            try makeDirectory(root + "/node_modules/pkg0")
            try makeFile(root + "/node_modules/pkg0/index.js", "module.exports = 0")
        }
        try await scenario.watch()
        points.append(try await scenario.checkpoint("start", acceptMarkerTimeout: true))
        if points[0].approximateEverywhere { counts["approximate everywhere", default: 0] += 1 }
        counts["checkpoints"] = 1
        for round in 0..<rounds {
            let operations = random.int(in: 1...6)
            for _ in 0..<operations { try await randomOperation() }
            if random.chance(0.7) {
                step += 1
                log.append("checkpoint r\(round)")
                let point = try await scenario.checkpoint("r\(round)", acceptMarkerTimeout: true)
                if point.snapshot.approximate { log.append("(r\(round) approximate: \(point.approximatePaths))") }
                if point.approximateEverywhere { counts["approximate everywhere", default: 0] += 1 }
                points.append(point)
                counts["checkpoints", default: 0] += 1
            }
            if round >= 2, random.chance(0.25) { try await randomRestore() }
        }
        // Everything done so far is recorded before the history is compared with the disk.
        _ = try await scenario.checkpoint("end")
        try await scenario.expectHistoryMatchesDisk()
        await scenario.stop()
        print("model seed 0x\(String(seed, radix: 16)): \(step) steps, " + counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
        #expect((counts["restores"] ?? 0) > 0, "seed 0x\(String(seed, radix: 16)) restored nothing")
        // Restores to a checkpoint approximate everywhere are not compared with it: past 5% of the
        // checkpoints, the run checks too little.
        let everywhere = counts["approximate everywhere"] ?? 0, checkpoints = counts["checkpoints"] ?? 0
        #expect(everywhere * 20 <= checkpoints, "seed 0x\(String(seed, radix: 16)): \(everywhere) of \(checkpoints) checkpoints were approximate with no paths listed (the limit is 5%)")
    }

    // MARK: Operations

    /// The folder's items now, ignored ones left out: path keys to digest items, and the raw paths.
    private func listing() async throws -> (digest: TreeDigest, files: [String], folders: [String], links: [String]) {
        let root = scenario.folder
        let (digest, raw) = try await offPool { () -> (TreeDigest, [(String, TreeDigest.Kind)]) in
            var raw: [(String, TreeDigest.Kind)] = []
            try Self.walk(root, "", into: &raw)
            return (try TreeDigest.of(root, options: TreeDigest.Options(exclude: { ModelRun.isIgnored($0) })), raw)
        }
        let visible = raw.filter { !Self.isIgnored($0.0) }
        return (digest, visible.filter { $0.1 == .file }.map(\.0), visible.filter { $0.1 == .directory }.map(\.0),
                visible.filter { $0.1 == .symlink }.map(\.0))
    }

    /// Every item below `directory` with its exact name bytes.
    private static func walk(_ directory: String, _ relative: String, into items: inout [(String, TreeDigest.Kind)]) throws {
        guard let stream = opendir(directory) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != "." && name != ".." { names.append(name) }
        }
        closedir(stream)
        for name in names.sorted(by: { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }) {
            let path = directory + "/" + name, key = relative.isEmpty ? name : relative + "/" + name
            var info = stat()
            guard lstat(path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                items.append((key, .directory))
                try walk(path, key, into: &items)
            case S_IFLNK: items.append((key, .symlink))
            case S_IFREG: items.append((key, .file))
            default: items.append((key, .other))
            }
        }
    }

    /// A random item, or nil if there is none.
    private func any<T>(_ items: [T]) -> T? {
        items.isEmpty ? nil : random.pick(items)
    }

    private func contents() -> [UInt8] {
        switch random.below(10) {
        case 0: return []
        case 1: return random.bytes(100_000)
        default: return random.bytes(random.int(in: 1...300))
        }
    }

    /// A new name in `parent` ("" for the top level), from a small pool so names collide often.
    private func newName(in parent: String, folder: Bool) -> String {
        if parent.isEmpty { return random.pick(Self.topNames) }
        let name = random.pick(folder ? Self.innerFolders : Self.innerFiles)
        return parent + "/" + name
    }

    private func randomOperation() async throws {
        step += 1
        let (_, files, folders, links) = try await listing()
        // Folders below the top level stay shallow: at most two levels.
        let parents = [""] + folders.filter { $0.split(separator: "/").count < 3 }
        var described = ""
        let choice = random.below(100)
        let root = scenario.folder
        func full(_ relative: String) -> String { root + "/" + relative }
        func check(_ result: Int32, _ what: String) throws {
            guard result == 0 else {
                throw ScenarioFailure("\(what): \(String(cString: strerror(errno))); \(context)")
            }
        }
        switch choice {
        case 0..<18:  // write a new file or replace one, in place or as an editor saves
            let path = random.chance(0.5) && !files.isEmpty ? random.pick(files) : newName(in: random.pick(parents), folder: false)
            var info = stat()
            if lstat(full(path), &info) == 0 && info.st_mode & S_IFMT == S_IFDIR { return }
            let bytes = contents()
            if random.chance(0.5) || lstat(full(path), &info) != 0 || info.st_mode & S_IFMT != S_IFREG
                || info.st_mode & 0o200 == 0 {
                let temporary = full(path) + "~"
                try makeFile(temporary, bytes, mode: random.chance(0.8) ? 0o644 : 0o755)
                try check(rename(temporary, full(path)), "save \(path)")
                described = "save \(path) (\(bytes.count) bytes)"
            } else {
                try makeFile(full(path), bytes, mode: mode_t(info.st_mode & 0o7777))
                described = "write \(path) in place (\(bytes.count) bytes)"
            }
        case 18..<25:  // append
            guard let path = any(files) else { return }
            let descriptor = open(full(path), O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { return }  // read-only
            let bytes = random.bytes(random.int(in: 1...50))
            _ = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
            close(descriptor)
            described = "append \(bytes.count) to \(path)"
        case 25..<33:  // delete a file or link
            guard let path = any(files + links) else { return }
            try check(unlink(full(path)), "delete \(path)")
            described = "delete \(path)"
        case 33..<42:  // rename a file, maybe over another, maybe only its case or Unicode form
            guard let path = any(files) else { return }
            let parent = path.split(separator: "/").dropLast().joined(separator: "/")
            let target = newName(in: random.chance(0.7) ? parent : random.pick(parents), folder: false)
            var info = stat()
            if lstat(full(target), &info) == 0 && info.st_mode & S_IFMT == S_IFDIR { return }
            try check(rename(full(path), full(target)), "rename \(path) to \(target)")
            described = "rename \(path) to \(target)"
        case 42..<48:  // create a folder
            let path = newName(in: random.pick(parents), folder: true)
            guard mkdir(full(path), random.chance(0.8) ? 0o755 : 0o700) == 0 else { return }  // exists
            described = "mkdir \(path)"
        case 48..<53:  // remove a folder and everything in it (ignored items too)
            guard let path = any(folders) else { return }
            try removeTree(full(path))
            described = "rm -rf \(path)"
        case 53..<58:  // rename a folder (never into itself)
            guard let path = any(folders) else { return }
            let target = newName(in: random.pick(parents.filter { $0 != path && !$0.hasPrefix(path + "/") }), folder: true)
            var info = stat()
            guard lstat(full(target), &info) != 0 else { return }
            try check(rename(full(path), full(target)), "rename folder \(path) to \(target)")
            described = "rename folder \(path) to \(target)"
        case 58..<62:  // kind change: a file becomes a folder, or a folder a file
            if random.chance(0.5), let path = any(files) {
                try check(unlink(full(path)), "unlink \(path)")
                try check(mkdir(full(path), 0o755), "mkdir \(path)")
                described = "file \(path) becomes a folder"
            } else if let path = any(folders) {
                try removeTree(full(path))
                try makeFile(full(path), contents())
                described = "folder \(path) becomes a file"
            }
        case 62..<68:  // a symlink, new or over a file
            let path = random.chance(0.5) && !files.isEmpty ? random.pick(files) : newName(in: random.pick(parents), folder: false)
            var info = stat()
            if lstat(full(path), &info) == 0 {
                guard info.st_mode & S_IFMT != S_IFDIR else { return }
                try check(unlink(full(path)), "unlink \(path)")
            }
            let target = random.pick(["f0.txt", "../top.txt", "/etc/hosts", "missing", "d/../g.js"])
            try check(symlink(target, full(path)), "symlink \(path)")
            described = "symlink \(path) -> \(target)"
        case 68..<75:  // mode
            if random.chance(0.7), let path = any(files) {
                let mode = random.pick([0o600, 0o644, 0o755, 0o444, 0o640])
                try check(chmod(full(path), mode_t(mode)), "chmod \(path)")
                described = "chmod \(String(mode, radix: 8)) \(path)"
            } else if let path = any(folders) {
                let mode = random.pick([0o755, 0o700, 0o775])
                try check(chmod(full(path), mode_t(mode)), "chmod \(path)")
                described = "chmod \(String(mode, radix: 8)) \(path)/"
            }
        case 75..<81:  // dates
            guard let path = any(files + folders + links) else { return }
            let modified = timespec(tv_sec: 1_000_000_000 + random.below(800_000_000), tv_nsec: random.below(1_000_000_000))
            let created = timespec(tv_sec: 1_000_000_000 + random.below(800_000_000), tv_nsec: random.below(1_000_000_000))
            try setDates(full(path), modified: modified, created: created)
            described = "dates of \(path)"
        case 81..<88:  // xattrs
            guard let path = any(files + folders) else { return }
            let name = random.pick(["com.example.one", "com.example.two"])
            var info = stat()
            guard lstat(full(path), &info) == 0, info.st_mode & 0o200 != 0 else { return }  // needs write permission
            if random.chance(0.7) {
                try setExtendedAttribute(full(path), name, Data(random.bytes(random.int(in: 0...200))))
                described = "set \(name) on \(path)"
            } else {
                _ = removexattr(full(path), name, XATTR_NOFOLLOW)
                described = "remove \(name) from \(path)"
            }
        default:  // ignored paths: node_modules packages and *.tmp files anywhere
            let package = "node_modules/pkg\(random.below(4))"
            switch random.below(5) {
            case 0:
                try makeDirectory(full("node_modules"))
                try makeDirectory(full(package))
                try makeFile(full(package + "/index.js"), contents())
                described = "write \(package)/index.js"
            case 1:
                try removeTree(full(package))
                described = "rm -rf \(package)"
            case 2, 3:
                let parent = random.pick(parents)
                let path = (parent.isEmpty ? "" : parent + "/") + random.pick(["w.tmp", "build.tmp"])
                var info = stat()
                if lstat(full(path), &info) == 0 && info.st_mode & S_IFMT == S_IFDIR { return }
                try makeFile(full(path), contents())
                described = "write \(path)"
            default:
                let tmp = try await offPool { [root] () -> [String] in
                    var raw: [(String, TreeDigest.Kind)] = []
                    try Self.walk(root, "", into: &raw)
                    return raw.filter { $0.0.hasSuffix(".tmp") && $0.1 == .file }.map(\.0)
                }
                guard let path = any(tmp) else { return }
                try check(unlink(full(path)), "delete \(path)")
                described = "delete \(path)"
            }
        }
        if !described.isEmpty { log.append(described) }
    }

    // MARK: Restores

    /// Ignored items with what a restore must leave alone: the item, its inode and change time.
    private func ignoredState() async throws -> [String: String] {
        let root = scenario.folder
        return try await offPool {
            let all = try TreeDigest.of(root)
            var state: [String: String] = [:]
            var raw: [(String, TreeDigest.Kind)] = []
            try ModelRun.walk(root, "", into: &raw)
            for (path, _) in raw where ModelRun.isIgnored(path) {
                var info = stat()
                guard lstat(root + "/" + path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                state[TreeDigest.key(path)] = "\(all[path].map(\.description) ?? "?") inode \(info.st_ino) ctime \(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
            }
            return state
        }
    }

    private func randomRestore() async throws {
        step += 1
        let point = random.pick(points)
        let scope: String? = random.chance(0.7) ? nil : random.pick(Self.topNames)
        let before = try await scenario.digest()
        let ignoredBefore = try await ignoredState()
        let what = "restore \(scope ?? "the folder") to \(point.snapshot.label ?? "?")"
            + (point.approximatePaths.isEmpty ? "" : " (approximate: \(point.approximatePaths))")
            + (point.approximateEverywhere ? " (approximate everywhere)" : "")
        log.append(what)
        // A restore of a path that is not there now and was not then is refused: nothing to do.
        if let scope, before[scope] == nil && before.items.keys.allSatisfy({ !$0.hasPrefix(scope + "/") }),
           point.digest[scope] == nil && point.digest.items.keys.allSatisfy({ !$0.hasPrefix(scope + "/") }) {
            log.append("(nothing at \(scope))")
            return
        }
        let result = try await scenario.restore(to: .snapshot(point.snapshot.id), paths: scope.map { [$0] })
        counts["restores", default: 0] += 1
        if scope != nil { counts["one-item restores", default: 0] += 1 }
        if !result.notRestored.isEmpty { counts["restores keeping folders with ignored items", default: 0] += 1 }
        let after = try await scenario.digest()
        let ignoredAfter = try await ignoredState()

        // Folders that hold ignored items stay (with them) even where the checkpoint has none.
        func inScope(_ key: String) -> Bool { scope.map { key == $0 || key.hasPrefix($0 + "/") } ?? true }
        var kept = Set<String>()
        for key in ignoredBefore.keys {
            var parts = key.split(separator: "/").map(String.init)
            parts.removeLast()
            while !parts.isEmpty {
                let ancestor = parts.joined(separator: "/")
                if !Self.isIgnored(ancestor) && inScope(ancestor) { kept.insert(ancestor) }
                parts.removeLast()
            }
        }
        var expected = before.filter { !inScope($0) }.items.merging(point.digest.filter(inScope).items) { $1 }
        // A folder holding ignored items that was something else then cannot be replaced: it stays
        // as it is now with everything in it, each item reported as not restored.
        var allowedNotRestored = Set<String>()
        for key in kept where point.digest.items[key] != nil && point.digest.items[key]?.kind != .directory {
            for (item, value) in before.items where item == key || item.hasPrefix(key + "/") {
                expected[item] = value
                allowedNotRestored.insert(item)
            }
        }
        // One that did not exist then stays too, reported.
        for key in kept where point.digest.items[key] == nil {
            expected[key] = before.items[key]
            allowedNotRestored.insert(key)
        }
        // An accepted approximate checkpoint (a marker came late) may show its paths at an older
        // recorded version: those are not compared. No data is lost either way: the undo below
        // must give back exactly the state before.
        let loose = point.approximatePaths.map(TreeDigest.key)
        func compared(_ key: String) -> Bool {
            !point.approximateEverywhere && !loose.contains { key == $0 || key.hasPrefix($0 + "/") }
        }
        let differences = after.filter(compared).differences(from: TreeDigest(items: expected).filter(compared))
        #expect(differences.isEmpty, "after \(what):\n\(differences.joined(separator: "\n"))\n\(context)")
        // Each line is "<path>: <reason>".
        let unexpected = result.notRestored.filter { line in
            let path = line.components(separatedBy: ": ").first ?? line
            return !allowedNotRestored.contains(TreeDigest.key(path))
        }
        #expect(unexpected.isEmpty, "not restored: \(result.notRestored)\n\(context)")
        #expect(ignoredAfter == ignoredBefore, "the restore touched ignored paths: \(Self.changes(ignoredBefore, ignoredAfter))\n\(context)")
        guard differences.isEmpty else { throw ScenarioFailure("model diverged: \(context)") }

        if random.chance(0.5) {
            step += 1
            log.append("undo it")
            counts["undos", default: 0] += 1
            let undo = try await scenario.restore(to: .beforeRestore(result.beforeSnapshotID))
            #expect(undo.isComplete, "undo not complete: \(undo.notRestored)\n\(context)")
            let undone = try await scenario.digest().differences(from: before)
            #expect(undone.isEmpty, "after the undo:\n\(undone.joined(separator: "\n"))\n\(context)")
            #expect(try await ignoredState() == ignoredBefore, "the undo touched ignored paths\n\(context)")
            guard undone.isEmpty else { throw ScenarioFailure("model diverged: \(context)") }
        }
    }

    private static func changes(_ before: [String: String], _ after: [String: String]) -> [String] {
        Set(before.keys).union(after.keys).sorted().compactMap { key in
            before[key] == after[key] ? nil : "\(key): \(before[key] ?? "absent") -> \(after[key] ?? "absent")"
        }.prefix(10).map { $0 }
    }
}
