import CoreServices
import Darwin
import Foundation
import Testing
@testable import UndoKit
import UndoTestSupport

@Suite("Snapshot store", .temporaryAPFSVolume(sizeMegabytes: 300), .timeLimit(.minutes(5)))
struct SnapshotStoreTests {
    // MARK: Many paths in one capture

    @Test("a capture of 3,000 paths records deletions once per root, not by sorting the history per path, and only below each root")
    func manyRootsAndNeighbours() async throws {
        try await TimingBudget.check(["capture of 3,000 paths": .init(cpu: .seconds(5) * timingSlack)]) { meter in
            try await StoreFixture.with(files: ["a/x": "x", "a-b": "sibling", "a.txt": "sibling", "keep.txt": "k"]) { fixture in
                try await offPool {
                    for index in 0..<3_000 { try fixture.write("many/f\(index).txt", "\(index)") }
                }
                let (folder, _) = try await fixture.store.watch(fixture.watched)
                try await offPool {
                    for index in 0..<3_000 where index % 3 == 0 { try remove(fixture.path("many/f\(index).txt")) }
                    try remove(fixture.path("a/x"))
                    guard rmdir(fixture.path("a")) == 0 else { throw POSIXError(.EIO) }
                }
                // As the watcher sends a batch: every path named, plus "a", whose neighbours "a-b" and
                // "a.txt" sort between "a" and "a/x" by bytes and must not be taken for its contents.
                let paths = (0..<3_000).map { "many/f\($0).txt" } + ["a"]
                let result = try await meter.measure("capture of 3,000 paths") {
                    try await fixture.store.capture(folder: folder.id, paths: paths)
                }
                #expect(result.deletionsRecorded == 1_000 + 2)
                let tree = try await fixture.tree(folder.id, at: try #require(result.snapshot))
                #expect(tree["a"] == nil && tree["a/x"] == nil)
                #expect(tree["a-b"]?.kind == .file && tree["a.txt"]?.kind == .file && tree["keep.txt"]?.kind == .file)
                #expect(tree["many/f0.txt"] == nil && tree["many/f1.txt"]?.kind == .file)
                try await fixture.expectHistoryMatchesDisk(folder.id)
            }
        }
    }

    // MARK: Baseline

    @Test("a baseline copies every file byte for byte and records the folder as it is", .safety("R2"))
    func baselineCopiesEverything() async throws {
        let files = ["a.txt": "alpha", "src/main.swift": "print(1)", "src/deep/er/x.txt": "x", "empty.txt": "",
                     ".git/HEAD": "ref: refs/heads/main", "node_modules/left-pad/index.js": "ignored"]
        try await StoreFixture.with(files: files) { fixture in
            try FileManager.default.createDirectory(atPath: fixture.path("empty-dir"), withIntermediateDirectories: false)
            let (folder, result) = try await fixture.store.watch(fixture.watched)
            let snapshot = try #require(result.snapshot)
            #expect(snapshot.trigger == .baseline)
            let tree = try await fixture.tree(folder.id, at: snapshot)
            #expect(Set(tree.keys) == ["a.txt", "src", "src/main.swift", "src/deep", "src/deep/er", "src/deep/er/x.txt",
                                       "empty.txt", ".git", ".git/HEAD", "empty-dir"])
            for (path, contents) in files where !path.hasPrefix("node_modules") {
                let entry = try #require(tree[path])
                #expect(entry.kind == .file && entry.issue == nil)
                #expect(try hashOf(fixture.copyPath(entry)) == hashOf(fixture.path(path)), "\(path)")
                #expect(try String(contentsOfFile: fixture.copyPath(entry), encoding: .utf8) == contents)
            }
            #expect(try fixture.partialDirectories().isEmpty)
            #expect(try await fixture.journal.pendingSnapshots().isEmpty)
            #expect(result.copied == 5 && result.directories == 5 && result.deletionsRecorded == 0)

            // Nothing changed: a second baseline records nothing.
            let again = try await fixture.store.baseline(folder: folder.id)
            #expect(again.snapshot == nil && again.copied == 0 && again.unchanged == 10)
            #expect(try fixture.partialDirectories().isEmpty)
            #expect(try await fixture.journal.pendingSnapshots().isEmpty)
        }
    }

    @Test("copies keep mode, flags, dates to the nanosecond, extended attributes, resource fork, ACL and symlinks", .safety("R5"))
    func metadataIsPreserved() async throws {
        try await StoreFixture.with(files: ["plain.txt": "plain", "locked.txt": "locked", "dir/child.txt": "child"]) { fixture in
            let plain = fixture.path("plain.txt")
            #expect(chmod(plain, 0o640) == 0)
            try setExtendedAttribute(plain, "com.example.note", Data("hello".utf8))
            try setExtendedAttribute(plain, "com.apple.ResourceFork", Data(repeating: 0xAB, count: 5000))
            try denyDelete(plain)
            #expect(chflags(plain, UInt32(UF_HIDDEN)) == 0)
            try setDates(plain, modified: timespec(tv_sec: 1_700_000_000, tv_nsec: 123_456_789),
                         created: timespec(tv_sec: 1_600_000_000, tv_nsec: 987_654_321))
            #expect(chflags(fixture.path("locked.txt"), UInt32(UF_IMMUTABLE)) == 0)
            #expect(symlink("nowhere/missing", fixture.path("dangling")) == 0)
            #expect(symlink("dir", fixture.path("to-dir")) == 0)
            #expect(symlink("/etc/hosts", fixture.path("absolute")) == 0)
            let dir = fixture.path("dir")
            try setExtendedAttribute(dir, "com.example.dir", Data("d".utf8))
            try denyDelete(dir)
            #expect(chflags(dir, UInt32(UF_HIDDEN)) == 0)
            try setDates(dir, modified: timespec(tv_sec: 1_650_000_000, tv_nsec: 111), created: timespec(tv_sec: 1_550_000_000, tv_nsec: 222))
            #expect(chmod(dir, 0o555) == 0)

            let (folder, result) = try await fixture.store.watch(fixture.watched)
            let tree = try await fixture.tree(folder.id, at: try #require(result.snapshot))
            #expect(result.metadataNotPreserved.isEmpty)
            for name in ["plain.txt", "locked.txt", "dir", "dir/child.txt", "dangling", "to-dir", "absolute"] {
                let entry = try #require(tree[name], "\(name)")
                #expect(entry.issue == nil, "\(name)")
                let original = try lstatOf(fixture.path(name))
                let copyPath = try fixture.copyPath(entry)
                let copy = try lstatOf(copyPath)
                #expect(copy.st_mode == original.st_mode, "\(name) mode")
                #expect(copy.st_flags == original.st_flags, "\(name) flags")
                #expect(FileTime(copy.st_mtimespec) == FileTime(original.st_mtimespec), "\(name) mtime")
                #expect(FileTime(copy.st_birthtimespec) == FileTime(original.st_birthtimespec), "\(name) btime")
                #expect(try extendedAttributes(copyPath) == extendedAttributes(fixture.path(name)), "\(name) xattrs")
                #expect(aclText(copyPath) == aclText(fixture.path(name)), "\(name) ACL")
                // The entry describes the original.
                #expect(entry.mode == UInt16(original.st_mode) && entry.bsdFlags == original.st_flags)
                #expect(entry.mtime == FileTime(original.st_mtimespec) && entry.btime == FileTime(original.st_birthtimespec))
            }
            #expect(try aclText(fixture.copy(tree, "plain.txt")) != nil)
            #expect(try extendedAttributes(fixture.copy(tree, "plain.txt"))["com.apple.ResourceFork"]?.count == 5000)
            for (name, target) in [("dangling", "nowhere/missing"), ("to-dir", "dir"), ("absolute", "/etc/hosts")] {
                let entry = try #require(tree[name])
                #expect(entry.kind == .symlink)
                #expect(entry.linkTarget == Data(target.utf8))
                var buffer = [CChar](repeating: 0, count: 1024)
                let length = readlink(try fixture.copyPath(entry), &buffer, buffer.count)
                #expect(String(decoding: buffer[0..<max(length, 0)].map { UInt8(bitPattern: $0) }, as: UTF8.self) == target)
            }
        }
    }

    @Test("a 100 MB file's copy uses almost no space, and editing the original leaves the copy as it was", .safety("M06"),
          .temporaryAPFSVolume(sizeMegabytes: 400))
    func largeFileIsCloned() async throws {
        try await StoreFixture.with { fixture in try await ExclusiveTestWork.run {
            let big = fixture.path("big.bin")
            let originalHash = try await offPool {
                try Data(repeating: 0x5A, count: 100 * 1024 * 1024).write(to: URL(fileURLWithPath: big))
                return try hashOf(big)
            }
            let before = try freeBytes(fixture.watched)
            let (folder, result) = try await fixture.store.watch(fixture.watched)
            let after = try freeBytes(fixture.watched)
            let entry = try await fixture.entry(folder.id, result, "big.bin")
            let copy = try fixture.copyPath(entry)
            #expect(before - after < 5 * 1024 * 1024, "baseline used \(before - after) bytes")
            let unshared = try unsharedBlocks(copy, of: big)
            #expect(unshared.isEmpty, "the copy does not share the original's blocks at \(unshared)")
            let privateBytes = try privateSize(copy)
            #expect(privateBytes < 1024 * 1024, "the copy has \(privateBytes) private bytes")

            let (copyHash, editedHash) = try await offPool {
                let handle = try #require(FileHandle(forUpdatingAtPath: big))
                try handle.seek(toOffset: 10 * 1024 * 1024)
                handle.write(Data(repeating: 0x00, count: 1024 * 1024))
                try handle.close()
                return (try hashOf(copy), try hashOf(big))
            }
            #expect(copyHash == originalHash)
            #expect(editedHash != originalHash)
        } }
    }

    @Test("names keep their exact bytes: composed and decomposed accents, emoji, spaces", .safety("M33"))
    func exactNames() async throws {
        let names = ["caf\u{E9}-composed.txt", "cafe\u{301}-decomposed.txt", "emoji-\u{1F642}.txt", "with space.txt"]
        try await StoreFixture.with { fixture in
            for name in names { try fixture.write(name, name) }
            let (folder, result) = try await fixture.store.watch(fixture.watched)
            let snapshot = try #require(result.snapshot)
            let tree = try await fixture.tree(folder.id, at: snapshot)
            #expect(Set(tree.keys.map { Array($0.utf8) }) == Set(names.map { Array($0.utf8) }))
            let storedNames = try #require(try StoreFiles.namesBlocking(in: fixture.layout.path(of: "\(folder.uuid)/\(snapshot.uuid)")))
            #expect(Set(storedNames.map { Array($0.utf8) }) == Set(names.map { Array($0.utf8) }))
        }
    }

    @Test("a path longer than PATH_MAX in the watched folder is copied")
    func pathBeyondPathMax() async throws {
        try await StoreFixture.with { fixture in
            let components = (0..<5).map { String(repeating: Character(String($0)), count: 200) }
            try writeDeep(fixture.watched, components, "deep")
            let (folder, result) = try await fixture.store.watch(fixture.watched)
            let relative = components.joined(separator: "/")
            #expect(fixture.path(relative).utf8.count > Int(PATH_MAX))
            let entry = try await fixture.entry(folder.id, result, relative)
            let stored = try #require(entry.storedPath).split(separator: "/").map(String.init)
            #expect(try readDeep(fixture.layout.root, stored) == "deep")
        }
    }

    // MARK: Changes

    @Test("capture records changed, new and deleted paths (a deleted folder with everything in it) and skips the rest")
    func captureChanges() async throws {
        let files = ["a.txt": "one", "b.txt": "bee", "dir/x.txt": "x", "dir/y/z.txt": "z", "keep.txt": "keep"]
        try await StoreFixture.with(files: files) { fixture in
            let (folder, baseline) = try await fixture.store.watch(fixture.watched)
            let first = try #require(baseline.snapshot)
            try fixture.write("a.txt", "two")
            #expect(unlink(fixture.path("b.txt")) == 0)
            try FileManager.default.removeItem(atPath: fixture.path("dir"))
            try fixture.write("new.txt", "new")
            fixture.clock.advance(by: 60)
            let result = try await fixture.store.capture(folder: folder.id, paths: ["a.txt", "b.txt", "dir", "new.txt", "keep.txt"],
                                                         label: "edit")
            let second = try #require(result.snapshot)
            let recorded = try await fixture.entries(in: second)
            #expect(Set(recorded.keys) == ["a.txt", "b.txt", "dir", "dir/x.txt", "dir/y", "dir/y/z.txt", "new.txt"])
            for deleted in ["b.txt", "dir", "dir/x.txt", "dir/y", "dir/y/z.txt"] { #expect(recorded[deleted]?.kind == .deleted) }
            #expect(result.unchanged == 1 && result.deletionsRecorded == 5)
            #expect(Set(try await fixture.tree(folder.id, at: second).keys) == ["a.txt", "keep.txt", "new.txt"])
            let oldA = try #require(try await fixture.tree(folder.id, at: first)["a.txt"])
            let newA = try #require(recorded["a.txt"])
            #expect(try String(contentsOfFile: fixture.copyPath(oldA), encoding: .utf8) == "one")
            #expect(try String(contentsOfFile: fixture.copyPath(newA), encoding: .utf8) == "two")

            // Nothing changed since: no snapshot, nothing left behind.
            let none = try await fixture.store.capture(folder: folder.id, paths: ["a.txt", "keep.txt", "missing"])
            #expect(none.snapshot == nil)
            #expect(try fixture.partialDirectories().isEmpty)
            #expect(try await fixture.journal.pendingSnapshots().isEmpty)

            // A folder replaced by a file: what was below it is gone. The folder above the path is
            // not a folder any more, so the capture widens and records the file in its place too.
            try FileManager.default.createDirectory(atPath: fixture.path("d2/sub"), withIntermediateDirectories: true)
            try fixture.write("d2/sub/f.txt", "f")
            _ = try await fixture.store.capture(folder: folder.id, paths: ["d2"])
            try FileManager.default.removeItem(atPath: fixture.path("d2"))
            try fixture.write("d2", "now a file")
            let replaced = try #require(try await fixture.store.capture(folder: folder.id, paths: ["d2/sub/f.txt"]).snapshot)
            #expect(try await fixture.entries(in: replaced).mapValues(\.kind)
                    == ["d2": .file, "d2/sub": .deleted, "d2/sub/f.txt": .deleted])

            await #expect(throws: Journal.Problem.self) {
                try await fixture.store.capture(folder: folder.id, paths: ["../outside"])
            }
        }
    }

    // MARK: Ignore rules

    @Test("ignored folders are never opened or copied; .git is copied", .safety("R10", "M63"))
    func ignoredNeverOpened() async throws {
        let files = ["src/a.txt": "a", ".git/HEAD": "ref", "node_modules/pkg/index.js": "js", "x.tmp": "tmp",
                     "sub/.DS_Store": "ds", "node_modules/locked/inner.txt": "secret"]
        try await StoreFixture.with(files: files) { fixture in
            // A folder nobody may read inside an ignored folder: opening it would fail and be reported.
            #expect(chmod(fixture.path("node_modules/locked"), 0) == 0)
            defer { chmod(fixture.path("node_modules/locked"), 0o755) }
            let (folder, result) = try await fixture.store.watch(fixture.watched)
            let tree = try await fixture.tree(folder.id, at: try #require(result.snapshot))
            #expect(Set(tree.keys) == ["src", "src/a.txt", ".git", ".git/HEAD", "sub"])
            #expect(result.unreadable.isEmpty)
            #expect(try StoreFiles.namesBlocking(in: fixture.layout.path(of: "\(folder.uuid)/\(result.snapshot!.uuid)"))?
                .sorted() == [".git", "src", "sub"])
        }
    }

    @Test("Rule 10: changing ignore rules never records deletions; removing a rule copies the newly included paths", .safety("R10", "M64", "M65"))
    func rule10_ruleChangesNeverRecordDeletions() async throws {
        let files = ["app.log": "log 1", "keep.txt": "keep", "gone.txt": "gone", "logs/old.log": "old"]
        try await StoreFixture.with(files: files) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            // Adding a rule: nothing is walked or recorded, the history of app.log stays.
            let added = IgnoreRules.defaultText + "*.log\n"
            #expect(try await fixture.store.setIgnoreRules(added, folder: folder.id) == nil)
            try fixture.write("app.log", "log 2")
            #expect(try await fixture.store.capture(folder: folder.id, paths: ["app.log"]).snapshot == nil)
            // A full rescan records no deletion for the ignored files either.
            #expect(unlink(fixture.path("logs/old.log")) == 0)
            let rescan = try await fixture.store.baseline(folder: folder.id)
            if let snapshot = rescan.snapshot {  // the "logs" folder itself changed
                let recorded = try await fixture.entries(in: snapshot)
                #expect(recorded.values.allSatisfy { $0.kind != .deleted }, "\(recorded.keys.sorted())")
                #expect(recorded["app.log"] == nil && recorded["logs/old.log"] == nil)
            }
            #expect(rescan.deletionsRecorded == 0)
            let current = try await fixture.journal.currentEntries(folder: folder.id, roots: nil)
            #expect(current["app.log"]?.kind == .file && current["logs/old.log"]?.kind == .file)

            // Removing the rule: changed and new .log files are copied, nothing else is recorded,
            // even a file deleted meanwhile (that is the watcher's job).
            try fixture.write("other.log", "other")
            #expect(unlink(fixture.path("gone.txt")) == 0)
            let result = try #require(try await fixture.store.setIgnoreRules(IgnoreRules.defaultText, folder: folder.id))
            let recorded = try await fixture.entries(in: try #require(result.snapshot))
            #expect(Set(recorded.keys) == ["app.log", "other.log"])
            #expect(recorded.values.allSatisfy { $0.kind == .file })
            #expect(try String(contentsOfFile: fixture.copyPath(recorded["app.log"]!), encoding: .utf8) == "log 2")
            #expect(try await fixture.journal.folder(folder.id)?.ignoreRules == IgnoreRules.defaultText)
        }
    }

    @Test("the engine's own data inside a folder is never walked into, whatever the rules say", .safety("R9", "M59"))
    func engineDataSkipped() async throws {
        try await StoreFixture.with(files: ["a.txt": "a", "EngineData/store/x": "copy"]) { fixture in
            let partial = try fixture.volume.makeScratchDirectory(named: "partial").path
            let job = CopyJob(folderPath: fixture.watched, device: try lstatOf(fixture.watched).st_dev,
                              rules: try IgnoreRules("", caseSensitive: false), scope: .everything, current: [:],
                              excluded: [FileIdentity(try lstatOf(fixture.path("EngineData")))], partialDirectory: partial,
                              storedPrefix: "F/S", hooks: StoreTestHooks(), cancel: CancelFlag())
            let outcome = try await StoreFiles.perform { try Copier.runBlocking(job) }
            #expect(outcome.skippedEngineData == ["EngineData"])
            #expect(outcome.entries.map(\.relativePath) == ["a.txt"])
        }
    }

    // MARK: What cannot be copied

    @Test("iCloud dataless files and folders are never opened or cloned, and are flagged", .safety("M58"))
    func datalessSkipped() async throws {
        let hooks = StoreTestHooks(isDataless: { $0 == "cloud/remote.pdf" || $0 == "cloud-dir" })
        let files = ["cloud/remote.pdf": "would download", "cloud/local.txt": "here", "cloud-dir/x.txt": "x"]
        try await StoreFixture.with(hooks: hooks, files: files) { fixture in
            let (folder, result) = try await fixture.store.watch(fixture.watched)
            let tree = try await fixture.tree(folder.id, at: try #require(result.snapshot))
            #expect(Set(result.dataless) == ["cloud/remote.pdf", "cloud-dir"])
            let remote = try #require(tree["cloud/remote.pdf"])
            #expect(remote.issue == .dataless && remote.storedPath == nil && remote.kind == .file)
            let directory = try #require(tree["cloud-dir"])
            #expect(directory.issue == .dataless && directory.storedPath == nil && directory.kind == .dir)
            #expect(tree["cloud-dir/x.txt"] == nil)
            #expect(tree["cloud/local.txt"]?.issue == nil)
            let snapshotDirectory = fixture.layout.path(of: "\(folder.uuid)/\(result.snapshot!.uuid)")
            #expect(!FileManager.default.fileExists(atPath: snapshotDirectory + "/cloud/remote.pdf"))
            #expect(!FileManager.default.fileExists(atPath: snapshotDirectory + "/cloud-dir"))
        }
    }

    @Test("store work runs with dataless-file downloads turned off", .safety("M58"))
    func materializationOff() async throws {
        let policy = try await StoreFiles.perform {
            getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        }
        #expect(policy == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
    }

    @Test("unreadable files and folders are flagged and the rest is copied", .safety("M67"))
    func unreadableFlagged() async throws {
        try await StoreFixture.with(files: ["ok.txt": "ok", "secret.txt": "s", "private/inner.txt": "i"]) { fixture in
            #expect(chmod(fixture.path("secret.txt"), 0) == 0)
            #expect(chmod(fixture.path("private"), 0) == 0)
            defer { chmod(fixture.path("private"), 0o755) }
            let (folder, result) = try await fixture.store.watch(fixture.watched)
            let tree = try await fixture.tree(folder.id, at: try #require(result.snapshot))
            #expect(Set(result.unreadable) == ["secret.txt", "private"])
            #expect(tree["secret.txt"]?.issue == .unreadable && tree["secret.txt"]?.storedPath == nil)
            #expect(tree["private"]?.issue == .unreadable && tree["private"]?.kind == .dir)
            #expect(tree["private/inner.txt"] == nil)
            #expect(try hashOf(fixture.copy(tree, "ok.txt")) == hashOf(fixture.path("ok.txt")))
        }
    }

    @Test("FIFOs are skipped and another volume mounted inside the folder is not walked into", .safety("M68"))
    func specialFilesAndMounts() async throws {
        try await StoreFixture.with(files: ["a.txt": "a"]) { fixture in
            #expect(mkfifo(fixture.path("pipe"), 0o600) == 0)
            let mountPoint = URL(fileURLWithPath: fixture.path("mnt"))
            try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: false)
            let inner = try await TemporaryAPFSVolume.create(fileSystem: .apfs, mountPoint: mountPoint)
            do {
                try Data("other volume".utf8).write(to: inner.root.appendingPathComponent("x.txt"))
                let (folder, result) = try await fixture.store.watch(fixture.watched)
                #expect(result.skippedSpecial == ["pipe"])
                #expect(result.nestedMounts == ["mnt"])
                let snapshot = try #require(result.snapshot)
                #expect(Set(try await fixture.tree(folder.id, at: snapshot).keys) == ["a.txt"])
            } catch {
                try? await inner.destroy()
                throw error
            }
            try await inner.destroy()
        }
    }

    // MARK: Clones only

    @Test("EXDEV and ENOTSUP from cloning fail the snapshot; nothing is copied in full and nothing is left behind", .safety("M71"),
          arguments: [EXDEV, ENOTSUP])
    func cloneErrorsFail(_ code: Int32) async throws {
        let hooks = StoreTestHooks(cloneError: { $0 == "b.txt" ? code : nil })
        try await StoreFixture.with(hooks: hooks, files: ["a.txt": "a", "b.txt": "b"]) { fixture in
            // The folder is added: the failure says so, so that it is watched and retried.
            let failed = await #expect(throws: BaselineFailed.self) { try await fixture.store.watch(fixture.watched) }
            #expect(failed?.underlying as? SnapshotStore.Problem == .cloneUnsupported(path: "b.txt", errno: code))
            let folders = try await fixture.journal.folders()
            #expect(folders.count == 1)  // watched, without a baseline yet
            #expect(try await fixture.journal.snapshot(at: Date(timeIntervalSince1970: 4_000_000_000), folder: folders[0].id) == nil)
            #expect(try await fixture.journal.pendingSnapshots().isEmpty)
            #expect(try StoreFiles.namesBlocking(in: fixture.layout.folderDirectory(folders[0].uuid)) ?? [] == [])
        }
    }

    @Test("a real EXDEV: copying into a store on another volume fails before anything is copied", .safety("M70", "M71"))
    func realCrossVolume() async throws {
        let other = try await TemporaryAPFSVolume.create()
        do {
            let folder = try other.makeScratchDirectory(named: "watched")
            try Data("data".utf8).write(to: folder.appendingPathComponent("a.txt"))
            let partial = try TemporaryAPFSVolume.requireCurrent().makeScratchDirectory(named: "partial").path
            let job = CopyJob(folderPath: folder.path, device: try lstatOf(folder.path).st_dev,
                              rules: try IgnoreRules("", caseSensitive: false), scope: .everything, current: [:],
                              excluded: [], partialDirectory: partial, storedPrefix: "F/S", hooks: StoreTestHooks(),
                              cancel: CancelFlag())
            await #expect(throws: SnapshotStore.Problem.cloneUnsupported(path: "a.txt", errno: EXDEV)) {
                try await StoreFiles.perform { try Copier.runBlocking(job) }
            }
            #expect(try StoreFiles.namesBlocking(in: partial) == [])
        } catch {
            try? await other.destroy()
            throw error
        }
        try await other.destroy()
    }

    @Test("a real ENOTSUP on HFS+: nothing is copied, and watching a folder there is refused", .safety("M71", "M70"))
    func realHFSPlus() async throws {
        let hfs = try await TemporaryAPFSVolume.create(fileSystem: .hfsPlus)
        do {
            let folder = try hfs.makeScratchDirectory(named: "watched")
            try Data("data".utf8).write(to: folder.appendingPathComponent("a.txt"))
            let partial = try hfs.makeScratchDirectory(named: "partial").path
            let job = CopyJob(folderPath: folder.path, device: try lstatOf(folder.path).st_dev,
                              rules: try IgnoreRules("", caseSensitive: false), scope: .everything, current: [:],
                              excluded: [], partialDirectory: partial, storedPrefix: "F/S", hooks: StoreTestHooks(),
                              cancel: CancelFlag())
            await #expect(throws: SnapshotStore.Problem.cloneUnsupported(path: "a.txt", errno: ENOTSUP)) {
                try await StoreFiles.perform { try Copier.runBlocking(job) }
            }
            #expect(try StoreFiles.namesBlocking(in: partial) == [])

            let locations = try hfs.makeEngineLocations()
            let journal = try await HistoryStartup.open(locations: locations, clock: TestWallClock()).journal
            let store = try await SnapshotStore.open(journal: journal, locations: locations)
            await #expect(throws: WatchRefusal.notAPFS(folder: folder.path, fileSystem: "hfs")) {
                try await store.watch(folder.path)
            }
            #expect(try await journal.folders().isEmpty)
            try await journal.close()
        } catch {
            try? await hfs.destroy()
            throw error
        }
        try await hfs.destroy()
    }

    @Test("when cloning fails otherwise, copyfile clones instead: no extra space, dates kept", .safety("R5"))
    func copyfileFallback() async throws {
        let hooks = StoreTestHooks(cloneError: { $0 == "big.bin" ? EIO : nil })
        try await StoreFixture.with(hooks: hooks) { fixture in
            let big = fixture.path("big.bin")
            try await offPool { try Data(repeating: 0x42, count: 8 * 1024 * 1024).write(to: URL(fileURLWithPath: big)) }
            try setDates(big, modified: timespec(tv_sec: 1_700_000_000, tv_nsec: 5), created: timespec(tv_sec: 1_500_000_000, tv_nsec: 7))
            let (folder, result) = try await fixture.store.watch(fixture.watched)
            let entry = try await fixture.entry(folder.id, result, "big.bin")
            #expect(entry.issue == nil)
            let copy = try fixture.copyPath(entry)
            let (copyHash, bigHash) = try await offPool { (try hashOf(copy), try hashOf(big)) }
            #expect(copyHash == bigHash)
            let unshared = try unsharedBlocks(copy, of: big)
            #expect(unshared.isEmpty, "the copy does not share the original's blocks at \(unshared)")
            let privateBytes = try privateSize(copy)
            #expect(privateBytes < 1024 * 1024, "the copy has \(privateBytes) private bytes")
            #expect(FileTime(try lstatOf(copy).st_birthtimespec) == FileTime(try lstatOf(big).st_birthtimespec))
            #expect(FileTime(try lstatOf(copy).st_mtimespec) == FileTime(try lstatOf(big).st_mtimespec))
        }
    }

    // MARK: Which folders can be watched

    @Test("folders on another volume, containing the engine's data or inside it are refused, also through symlinks", .safety("R9", "M59", "M70"))
    func refusals() async throws {
        let other = try await TemporaryAPFSVolume.create()
        do {
            try await StoreFixture.with { fixture in
                let store = fixture.store
                let volumeRoot = fixture.volume.root.path
                let dataRoot = fixture.locations.root.path
                let elsewhere = try other.makeScratchDirectory(named: "elsewhere").path
                let inside = dataRoot + "/inner"
                try FileManager.default.createDirectory(atPath: inside, withIntermediateDirectories: false)
                let links = try fixture.volume.makeScratchDirectory(named: "links").path
                for (name, target) in [("to-volume", volumeRoot), ("to-inside", inside), ("to-store", fixture.locations.storeRoot.path),
                                       ("to-elsewhere", elsewhere)] {
                    #expect(symlink(target, links + "/" + name) == 0)
                }
                await #expect(throws: WatchRefusal.otherVolume(folder: elsewhere, store: fixture.layout.root)) {
                    try await store.watch(elsewhere)
                }
                await #expect(throws: WatchRefusal.otherVolume(folder: elsewhere, store: fixture.layout.root)) {
                    try await store.watch(links + "/to-elsewhere")
                }
                func refusal(_ path: String) async -> WatchRefusal? {
                    do {
                        _ = try await store.watch(path)
                        return nil
                    } catch {
                        return error as? WatchRefusal
                    }
                }
                for path in [volumeRoot, links + "/to-volume", dataRoot] {
                    guard case .containsStore = await refusal(path) else { Issue.record("\(path) not refused as containing the data"); continue }
                }
                for path in [inside, links + "/to-inside", fixture.locations.storeRoot.path, links + "/to-store"] {
                    guard case .insideStore = await refusal(path) else { Issue.record("\(path) not refused as inside the data"); continue }
                }
                await #expect(throws: WatchRefusal.notFound(fixture.watched + "/missing")) {
                    try await store.watch(fixture.watched + "/missing")
                }
                await #expect(throws: WatchRefusal.notAbsolute("relative/path")) { try await store.watch("relative/path") }
                #expect(try await fixture.journal.folders().isEmpty)
                #expect(try StoreFiles.namesBlocking(in: fixture.layout.root) == [])

                _ = try await store.watch(fixture.watched)
                #expect(symlink(fixture.watched, links + "/to-watched") == 0)
                await #expect(throws: WatchRefusal.alreadyWatched(fixture.watched)) {
                    try await store.watch(links + "/to-watched")
                }
                #expect(try await fixture.journal.folders().count == 1)
            }
        } catch {
            try? await other.destroy()
            throw error
        }
        try await other.destroy()
    }

    // MARK: The store itself

    @Test("the store is named .noindex for Spotlight and carries a sticky Time Machine exclusion", .safety("M62"))
    func storeExcludedFromIndexingAndBackups() async throws {
        try await StoreFixture.with { fixture in
            let root = fixture.locations.storeRoot
            #expect(root.lastPathComponent == "store.noindex")
            #expect(getxattr(root.path, StoreFiles.backupExclusionAttribute, nil, 0, 0, XATTR_NOFOLLOW) > 0)
            var excludedByPath: DarwinBoolean = true
            #expect(CSBackupIsItemExcluded(root as CFURL, &excludedByPath))
            #expect(!excludedByPath.boolValue)  // sticky: travels with the folder, not a path rule

            // A store created by the first snapshot (no SnapshotStore yet) gets the same.
            let fresh = StoreLayout(root: try fixture.volume.makeScratchDirectory(named: "fresh")
                .appendingPathComponent("store.noindex"))
            let pending = PendingSnapshot(uuid: UUID().uuidString, folderID: 1, folderUUID: UUID().uuidString)
            _ = try await StoreFiles.makePartialDirectory(pending, in: fresh)
            #expect(CSBackupIsItemExcluded(URL(fileURLWithPath: fresh.root) as CFURL, &excludedByPath))
        }
    }

    @Test("a 10,000-file baseline stays fast")
    func baselineSpeed() async throws {
        try await TimingBudget.check(["10,000-file baseline": .init(cpu: .seconds(3 * timingSlack))]) { meter in
            try await StoreFixture.with { fixture in
                let root = fixture.watched
                try await offPool {
                    for directory in 0..<100 {
                        let path = root + "/d\(directory)"
                        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
                        for file in 0..<100 {
                            try Data("file \(directory)-\(file)".utf8).write(to: URL(fileURLWithPath: path + "/f\(file).txt"))
                        }
                    }
                }
                let (_, result) = try await meter.measure("10,000-file baseline") { try await fixture.store.watch(fixture.watched) }
                #expect(result.copied == 10_000)
            }
        }
    }

    /// A capture of paths inside a folder that is renamed while it runs (the nightly mass rename on a
    /// slow runner: a capture of 10,000 paths under `lib`, started by our own clones' events, found
    /// `lib` renamed to `src`): the folder's new name is not among its paths.
    @Test("a capture of paths in a folder renamed under it widens, and records the folder's files as renamed, not deleted and created",
          .safety("M12"))
    func folderRenamedUnderACapture() async throws {
        let files = Dictionary(uniqueKeysWithValues: (0..<40).map { ("lib/d\($0 % 4)/m\($0).ts", "m\($0)") })
        try await StoreFixture.with(files: files.merging(["top.txt": "t"]) { a, _ in a }) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            #expect(rename(fixture.path("lib"), fixture.path("src")) == 0)
            // Only paths under the old name, as a batch taken before the rename would have.
            let result = try await fixture.store.capture(folder: folder.id, paths: ["lib/d0/m0.ts", "lib/d1/m5.ts"])
            #expect(result.renames == files.count + 5, "\(result.renames) renames")  // files, d0-d3, lib
            for path in files.keys {
                let renamed = "src" + path.dropFirst(3)
                let newest = try #require(try await fixture.journal.history(of: renamed).last, "\(renamed)")
                #expect(newest.movedFrom == path, "\(renamed)")
                #expect(try await fixture.journal.history(of: path).last?.movedTo == renamed, "\(path)")
            }
            #expect(try await fixture.journal.history(of: "top.txt").count == 1)  // unchanged, not recorded again
            try await expectHistoryMatchesDisk(journal: fixture.journal, folder: folder.id, watched: fixture.watched,
                                               layout: fixture.layout)
        }
    }

    /// The same at nightly size: over 5,000 paths collapse to their top-level folder, so the capture
    /// is of `lib` itself, the folder that was renamed; nothing above it vanished.
    @Test("a capture of a folder that was itself renamed records its files as renamed, not deleted, and its new name with them",
          .safety("M12"))
    func capturedFolderItselfRenamed() async throws {
        let files = Dictionary(uniqueKeysWithValues: (0..<40).map { ("lib/d\($0 % 4)/m\($0).ts", "m\($0)") })
        try await StoreFixture.with(files: files.merging(["top.txt": "t"]) { a, _ in a }) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            #expect(rename(fixture.path("lib"), fixture.path("src")) == 0)
            let result = try await fixture.store.capture(folder: folder.id, paths: ["lib"])
            #expect(result.renames == files.count + 5, "\(result.renames) renames")  // files, d0-d3, lib
            for path in files.keys {
                let renamed = "src" + path.dropFirst(3)
                #expect(try await fixture.journal.history(of: renamed).last?.movedFrom == path, "\(renamed)")
            }
            #expect(try await fixture.journal.history(of: "src").last?.movedFrom == "lib")
            #expect(try await fixture.journal.history(of: "top.txt").count == 1)
            // The next capture, of the new name, finds nothing left to record.
            #expect(try await fixture.store.capture(folder: folder.id, paths: ["src"]).snapshot == nil)
            try await expectHistoryMatchesDisk(journal: fixture.journal, folder: folder.id, watched: fixture.watched,
                                               layout: fixture.layout)
        }
    }

    @Test("a folder moved deep into another part of the tree under a capture: widening reaches the watched folder and still pairs the renames",
          .safety("M12"))
    func folderMovedDeepUnderACapture() async throws {
        let files = Dictionary(uniqueKeysWithValues: (0..<20).map { ("a/b/c/lib/f\($0).txt", "f\($0)") })
        try await StoreFixture.with(files: files.merging(["x/y/z/keep.txt": "k"]) { a, _ in a }) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            #expect(rename(fixture.path("a/b/c/lib"), fixture.path("x/y/z/lib")) == 0)
            let result = try await fixture.store.capture(folder: folder.id, paths: ["a/b/c/lib/f3.txt"])
            #expect(result.renames == files.count + 1)
            for path in files.keys {
                let moved = "x/y/z/lib/" + path.split(separator: "/").last!
                #expect(try await fixture.journal.history(of: moved).last?.movedFrom == path, "\(moved)")
            }
            #expect(try await fixture.journal.history(of: "x/y/z/lib").last?.movedFrom == "a/b/c/lib")
            try await expectHistoryMatchesDisk(journal: fixture.journal, folder: folder.id, watched: fixture.watched,
                                               layout: fixture.layout)
        }
    }

    @Test("a folder deleted under a capture of paths in it: after widening, its files are recorded as deleted, with no new name")
    func folderDeletedUnderACapture() async throws {
        try await StoreFixture.with(files: ["a/lib/f1.txt": "1", "a/lib/f2.txt": "2", "a/keep.txt": "k"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            try FileManager.default.removeItem(atPath: fixture.path("a/lib"))
            let result = try await fixture.store.capture(folder: folder.id, paths: ["a/lib/f1.txt"])
            #expect(result.renames == 0)
            for path in ["a/lib/f1.txt", "a/lib/f2.txt", "a/lib"] {
                let newest = try #require(try await fixture.journal.history(of: path).last, "\(path)")
                #expect(newest.kind == .deleted && newest.movedTo == nil, "\(path)")
            }
            try await expectHistoryMatchesDisk(journal: fixture.journal, folder: folder.id, watched: fixture.watched,
                                               layout: fixture.layout)
        }
    }
}

@Suite("Snapshot store on a case-sensitive volume", .temporaryAPFSVolume(caseSensitive: true), .timeLimit(.minutes(5)))
struct SnapshotStoreCaseSensitiveTests {
    @Test("names differing only in case are two files, each copied", .safety("M33"))
    func caseOnlyDifferences() async throws {
        try await StoreFixture.with(files: ["README.md": "upper", "readme.md": "lower"]) { fixture in
            let (folder, result) = try await fixture.store.watch(fixture.watched)
            let tree = try await fixture.tree(folder.id, at: try #require(result.snapshot))
            #expect(Set(tree.keys) == ["README.md", "readme.md"])
            #expect(try String(contentsOfFile: fixture.copyPath(tree["README.md"]!), encoding: .utf8) == "upper")
            #expect(try String(contentsOfFile: fixture.copyPath(tree["readme.md"]!), encoding: .utf8) == "lower")
        }
    }
}

/// Creates `components` below `root` with `openat`, so the full path can exceed `PATH_MAX`.
private func writeDeep(_ root: String, _ components: [String], _ contents: String) throws {
    var fd = open(root, O_RDONLY | O_DIRECTORY)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    for component in components.dropLast() {
        guard mkdirat(fd, component, 0o755) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let next = openat(fd, component, O_RDONLY | O_DIRECTORY)
        close(fd)
        guard next >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        fd = next
    }
    defer { close(fd) }
    let file = openat(fd, components.last!, O_WRONLY | O_CREAT | O_EXCL, 0o644)
    guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(file) }
    _ = contents.withCString { write(file, $0, strlen($0)) }
}

private func readDeep(_ root: String, _ components: [String]) throws -> String {
    var fd = open(root, O_RDONLY | O_DIRECTORY)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    for component in components.dropLast() {
        let next = openat(fd, component, O_RDONLY | O_DIRECTORY)
        close(fd)
        guard next >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        fd = next
    }
    defer { close(fd) }
    let file = openat(fd, components.last!, O_RDONLY)
    guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(file) }
    var buffer = [UInt8](repeating: 0, count: 4096)
    let count = read(file, &buffer, buffer.count)
    return String(decoding: buffer[0..<max(count, 0)], as: UTF8.self)
}
