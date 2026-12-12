import Darwin
import Foundation
import os
import Testing
@testable import UndoKit
import UndoTestSupport

/// Everything below `root`, ignored items and temporary items included, by exact relative path:
/// the kind and, for files, a content hash; for symlinks, the target.
func rawTree(_ root: String) throws -> [String: String] {
    var result: [String: String] = [:]
    func walk(_ path: String, _ relative: String) throws {
        guard let stream = opendir(path) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { closedir(stream) }
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self) }
            if name == "." || name == ".." { continue }
            let child = path + "/" + name, childRelative = relative.isEmpty ? name : relative + "/" + name
            let info = try lstatOf(child)
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                result[childRelative] = "dir"
                try walk(child, childRelative)
            case S_IFLNK:
                var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
                let length = readlink(child, &buffer, buffer.count - 1)
                result[childRelative] = "link:" + String(decoding: buffer.prefix(max(0, length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            default:
                result[childRelative] = "file:" + (try hashOf(child))
            }
        }
    }
    try walk(root, "")
    return result
}

func contents(_ path: String) throws -> String {
    try String(contentsOfFile: path, encoding: .utf8)
}

func names(in directory: String) throws -> [[UInt8]] {
    try rawTree(directory).keys.filter { !$0.contains("/") }.map { Array($0.utf8) }
}

extension Journal {
    func pendingRestoreCount() async throws -> Int {
        try await withReader { try Int.fetchOne($0, sql: "SELECT count(*) FROM pending_restores") ?? 0 }
    }

    func snapshots(_ trigger: SnapshotTrigger) async throws -> [Snapshot] {
        try await allSnapshots().filter { $0.trigger == trigger }
    }

    func alerts(_ kind: AlertKind) async throws -> [Alert] {
        try await activeAlerts().filter { $0.kind == kind.rawValue }
    }
}

extension StoreFixture {
    /// A time to restore to: after everything recorded so far, before anything recorded next.
    func markTarget() -> Date {
        clock.advance(by: 60)
        let target = clock.now()
        clock.advance(by: 60)
        return target
    }

    /// Moves the test clock on, so the next snapshot is later than the last.
    func later(_ seconds: TimeInterval = 60) -> Date {
        clock.advance(by: seconds)
        return clock.now()
    }

    func plan(_ folder: FolderID, _ scope: RestoreScope = .folder, to point: RestorePoint,
              tier: LicenseTier = .pro) async throws -> RestorePlan {
        try await store.planRestore(folder: folder, scope: scope, at: point, tier: tier)
    }

    /// Plans and runs a restore with every confirmation given.
    @discardableResult
    func restore(_ folder: FolderID, _ scope: RestoreScope = .folder, to point: RestorePoint, unlock: Bool = false,
                 initiator: RestoreInitiator = .cliTerminal) async throws -> RestoreReport {
        let plan = try await plan(folder, scope, to: point)
        return try await store.restore(plan, confirmation: RestoreConfirmation(
            planHash: plan.hash, allowDeletes: true, unlockLocked: unlock, initiator: initiator), tier: .pro)
    }

    /// Records the folder as it is now (what the watcher would do after changes).
    func captureAll(_ folder: FolderID) async throws {
        _ = try await store.rescan(folder: folder, eventID: nil, deviceUUID: nil)
    }

    func expectNoTemporaryItems(sourceLocation: SourceLocation = #_sourceLocation) throws {
        let leftovers = try rawTree(watched).keys.filter { $0.contains(IgnoreRules.restoreTemporaryPrefix) }
        #expect(leftovers.isEmpty, "temporary items left: \(leftovers)", sourceLocation: sourceLocation)
    }
}

@Suite("Restore", .temporaryAPFSVolume(sizeMegabytes: 300), .timeLimit(.minutes(5)))
struct RestoreTests {
    @Test("an edited file gets back its bytes, mode, flags, dates (ns), xattrs and ACL; the restore can be undone", .safety("M01", "M34", "M35", "M72", "R3", "R5"))
    func editedFile() async throws {
        try await StoreFixture.with(files: ["a.txt": "version one"]) { fixture in
            let path = fixture.path("a.txt")
            try setExtendedAttribute(path, "com.example.tag", Data("then".utf8))
            try allowReadACL(path)
            #expect(chmod(path, 0o640) == 0)
            #expect(chflags(path, UInt32(UF_HIDDEN)) == 0)
            try setDates(path, modified: timespec(tv_sec: 1_700_000_000, tv_nsec: 123_456_789),
                         created: timespec(tv_sec: 1_600_000_000, tv_nsec: 987_654_321))
            let then = try lstatOf(path)
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()

            _ = fixture.later()
            try fixture.write("a.txt", "version two, longer")
            #expect(chmod(path, 0o644) == 0)
            #expect(chflags(path, 0) == 0)
            #expect(removexattr(path, "com.example.tag", XATTR_NOFOLLOW) == 0)
            try await fixture.captureAll(folder.id)
            _ = fixture.later()

            let plan = try await fixture.plan(folder.id, .paths(["a.txt"]), to: .time(target))
            #expect(plan.actions.map(\.kind) == [.replace])
            #expect(plan.notes == [RestorePlan.undoNote])
            let report = try await fixture.restore(folder.id, .paths(["a.txt"]), to: .time(target), initiator: .app)
            #expect(report.notes == [RestorePlan.editorNote])
            #expect(report.isComplete, "\(report.notRestored)")
            #expect(report.restored == ["a.txt"])
            #expect(try contents(path) == "version one")
            let now = try lstatOf(path)
            #expect(now.st_mode == then.st_mode)
            #expect(now.st_flags == then.st_flags)
            #expect(FileTime(now.st_mtimespec) == FileTime(then.st_mtimespec))
            #expect(FileTime(now.st_birthtimespec) == FileTime(then.st_birthtimespec))
            #expect(try extendedAttributes(path)["com.example.tag"] == Data("then".utf8))
            #expect(aclText(path)?.contains("allow") == true)
            #expect(report.beforeSnapshot.label?.hasPrefix("Before restore to ") == true)
            #expect(report.beforeSnapshot.label?.hasSuffix("(from the app)") == true)
            #expect(report.restoreSnapshot.trigger == .restore)
            #expect(report.restoreSnapshot.label?.hasPrefix("Restored to ") == true)
            #expect(try await fixture.journal.pendingRestoreCount() == 0)
            try fixture.expectNoTemporaryItems()
            try await fixture.expectHistoryMatchesDisk(folder.id)

            // Undo: back to the state the "before restore" snapshot saved.
            _ = fixture.later()
            let undo = try await fixture.restore(folder.id, .paths(["a.txt"]), to: .snapshot(report.beforeSnapshot.id))
            #expect(undo.isComplete)
            #expect(try contents(path) == "version two, longer")
            #expect(try extendedAttributes(path)["com.example.tag"] == nil)
        }
    }

    @Test("a deleted file comes back, with the folders above it re-created")
    func deletedFileAndParents() async throws {
        try await StoreFixture.with(files: ["d1/d2/f.txt": "deep", "d1/other.txt": "o"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()
            try remove(fixture.path("d1/d2/f.txt"))
            try remove(fixture.path("d1/other.txt"))
            #expect(rmdir(fixture.path("d1/d2")) == 0)
            #expect(rmdir(fixture.path("d1")) == 0)
            _ = fixture.later()
            try await fixture.captureAll(folder.id)

            let plan = try await fixture.plan(folder.id, .paths(["d1/d2/f.txt"]), to: .time(target))
            #expect(plan.actions.map(\.kind) == [.create, .create, .create])
            #expect(plan.actions.map(\.path) == ["d1", "d1/d2", "d1/d2/f.txt"])
            let report = try await fixture.restore(folder.id, .paths(["d1/d2/f.txt"]), to: .time(target))
            #expect(report.isComplete, "\(report.notRestored)")
            #expect(try contents(fixture.path("d1/d2/f.txt")) == "deep")
            #expect(access(fixture.path("d1/other.txt"), F_OK) != 0)  // outside the scope
            try await fixture.expectHistoryMatchesDisk(folder.id)
        }
    }

    @Test("a file that did not exist at the time: the error names the last time it existed")
    func notPresentThen() async throws {
        try await StoreFixture.with(files: ["gone.txt": "g", "keep.txt": "k"]) { fixture in
            let (folder, baseline) = try await fixture.store.watch(fixture.watched)
            _ = fixture.later()
            try remove(fixture.path("gone.txt"))
            try await fixture.captureAll(folder.id)
            let afterDeletion = fixture.later()
            await #expect(throws: RestoreProblem.notPresent(path: "gone.txt", lastExisted: baseline.snapshot?.createdAt)) {
                try await fixture.plan(folder.id, .paths(["gone.txt"]), to: .time(afterDeletion))
            }
            await #expect(throws: RestoreProblem.notPresent(path: "never.txt", lastExisted: nil)) {
                try await fixture.plan(folder.id, .paths(["never.txt"]), to: .time(afterDeletion))
            }
        }
    }

    @Test("a folder restore replaces, re-creates and deletes; what it deletes is saved first and the undo brings it back", .safety("M36", "R3"))
    func folderRestore() async throws {
        try await StoreFixture.with(files: ["a.txt": "a1", "b.txt": "b1", "src/c.txt": "c1"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let then = try rawTree(fixture.watched)
            let target = fixture.markTarget()
            try fixture.write("a.txt", "a2")
            try remove(fixture.path("b.txt"))
            try fixture.write("new.txt", "created after")
            try fixture.write("src/new/deep.txt", "created after, deeper")
            _ = fixture.later()
            try await fixture.captureAll(folder.id)
            try fixture.write("unsaved.txt", "not yet recorded")  // the restore saves it first
            let now = try rawTree(fixture.watched)

            let plan = try await fixture.plan(folder.id, to: .time(target))
            #expect(plan.deletions == 4, "\(plan.actions.map { "\($0.kind) \($0.path)" })")
            let kinds = Dictionary(uniqueKeysWithValues: plan.actions.map { ($0.path, $0.kind) })
            #expect(kinds["a.txt"] == .replace)
            #expect(kinds["b.txt"] == .create)
            #expect(kinds["new.txt"] == .delete)
            #expect(kinds["src/new"] == .delete)
            #expect(kinds["src/new/deep.txt"] == .delete)
            #expect(kinds["unsaved.txt"] == .delete)

            // Deletions need their own confirmation.
            await #expect(throws: RestoreProblem.deletionsNotConfirmed(4)) {
                try await fixture.store.restore(plan, confirmation: RestoreConfirmation(
                    planHash: plan.hash, allowDeletes: false, unlockLocked: false, initiator: .cliNoTerminal), tier: .pro)
            }
            #expect(try rawTree(fixture.watched) == now)
            #expect(try await fixture.journal.snapshots(.beforeRestore).isEmpty)

            let report = try await fixture.restore(folder.id, to: .time(target))
            #expect(report.isComplete, "\(report.notRestored)")
            #expect(try rawTree(fixture.watched) == then)
            try await fixture.expectHistoryMatchesDisk(folder.id)

            _ = fixture.later()
            let undo = try await fixture.restore(folder.id, to: .snapshot(report.beforeSnapshot.id))
            #expect(undo.isComplete, "\(undo.notRestored)")
            #expect(try rawTree(fixture.watched) == now)
        }
    }

    @Test("dry run without pending changes: nothing changes on disk (ctime included) and no restore records are written", .safety("M37", "R1"))
    func dryRun() async throws {
        try await StoreFixture.with(files: ["a.txt": "a1", "dir/b.txt": "b1"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()
            try fixture.write("a.txt", "a2")
            try fixture.write("c.txt", "c")
            try await fixture.captureAll(folder.id)
            let before = try statTree(fixture.watched)
            let snapshots = try await fixture.journal.allSnapshots()
            let plan = try await fixture.plan(folder.id, to: .time(target))
            #expect(plan.actions.count == 2)
            #expect(try statTree(fixture.watched) == before)
            #expect(try await fixture.journal.allSnapshots() == snapshots)
            #expect(try await fixture.journal.pendingRestoreCount() == 0)
        }
    }

    @Test("the folder changed after the preview: the restore refuses, writes nothing, and the new file survives", .safety("M38"))
    func planChanged() async throws {
        try await StoreFixture.with(files: ["a.txt": "a1"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()
            try fixture.write("a.txt", "a2")
            try await fixture.captureAll(folder.id)
            let plan = try await fixture.plan(folder.id, to: .time(target))
            try fixture.write("late.txt", "made after the preview")
            let snapshots = try await fixture.journal.allSnapshots()
            await #expect(throws: RestoreProblem.planChanged) {
                try await fixture.store.restore(plan, confirmation: RestoreConfirmation(
                    planHash: plan.hash, allowDeletes: true, unlockLocked: false, initiator: .cliTerminal), tier: .pro)
            }
            #expect(try contents(fixture.path("late.txt")) == "made after the preview")
            #expect(try contents(fixture.path("a.txt")) == "a2")
            #expect(try await fixture.journal.allSnapshots() == snapshots)
            #expect(try await fixture.journal.pendingRestoreCount() == 0)
        }
    }

    @Test("a file changed between the saving and its replacement is skipped and reported, with its newer version kept", .safety("M39"))
    func changedDuringRestore() async throws {
        let path = Locked<String?>(nil)
        let hooks = StoreTestHooks(afterBeforeSnapshot: {
            guard let path = path.value else { return }
            let fd = open(path, O_WRONLY | O_APPEND)
            _ = Darwin.write(fd, "!", 1)
            close(fd)
        })
        try await StoreFixture.with(hooks: hooks, files: ["a.txt": "a1", "b.txt": "b1"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()
            try fixture.write("a.txt", "a2")
            try fixture.write("b.txt", "b2")
            try await fixture.captureAll(folder.id)
            path.value = fixture.path("a.txt")
            let report = try await fixture.restore(folder.id, to: .time(target))
            #expect(report.notRestored.map(\.path) == ["a.txt"])
            #expect(try contents(fixture.path("a.txt")) == "a2!")
            #expect(try contents(fixture.path("b.txt")) == "b1")
            #expect(try await fixture.journal.alerts(.restoreIncomplete).count == 1)
            try fixture.expectNoTemporaryItems()
        }
    }

    @Test("Rule 10: a restore never reads, changes or deletes ignored paths, and keeps folders that hold them", .safety("R10", "M40", "M66"))
    func rule10_restoreNeverTouchesIgnoredPaths() async throws {
        try await StoreFixture.with(files: ["a.txt": "a1", "node_modules/pkg/index.js": "v1"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()
            try fixture.write("a.txt", "a2")
            try fixture.write("node_modules/pkg/index.js", "v2")
            try fixture.write("node_modules/added.js", "new")
            try fixture.write("later/node_modules/x.js", "kept")
            try fixture.write("later/plain.txt", "deleted")
            try await fixture.captureAll(folder.id)
            let ignoredBefore = try statTree(fixture.path("node_modules"))
            let plan = try await fixture.plan(folder.id, to: .time(target))
            #expect(!plan.actions.contains { $0.path.contains("node_modules") })
            #expect(plan.cannot.contains(RestoreCannot(path: "later", reason: .keepsItems)))
            let report = try await fixture.restore(folder.id, to: .time(target))
            #expect(try contents(fixture.path("a.txt")) == "a1")
            #expect(try statTree(fixture.path("node_modules")) == ignoredBefore)
            #expect(try contents(fixture.path("later/node_modules/x.js")) == "kept")
            #expect(access(fixture.path("later/plain.txt"), F_OK) != 0)
            #expect(report.notRestored.map(\.path) == ["later"])
        }
    }

    @Test("symlinks are restored as links, never followed; a folder replaced by a symlink is never written through", .safety("M41", "R5"))
    func symlinks() async throws {
        try await StoreFixture.with(files: ["a.txt": "a", "d/f.txt": "inside"]) { fixture in
            #expect(symlink("a.txt", fixture.path("link")) == 0)
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()
            let outside = try fixture.volume.makeScratchDirectory(named: "outside").path
            #expect(mkdir(outside + "/d", 0o755) == 0)
            let outsideBefore = try rawTree(outside)
            try remove(fixture.path("link"))
            #expect(symlink("elsewhere", fixture.path("link")) == 0)
            try remove(fixture.path("d/f.txt"))
            #expect(rmdir(fixture.path("d")) == 0)
            #expect(symlink(outside, fixture.path("d")) == 0)
            try await fixture.captureAll(folder.id)

            // Only the file below the symlinked folder: refused, nothing written outside.
            let single = try await fixture.plan(folder.id, .paths(["d/f.txt"]), to: .time(target))
            #expect(single.actions.isEmpty)
            #expect(single.cannot == [RestoreCannot(path: "d/f.txt", reason: .notAFolderInPath)])

            let report = try await fixture.restore(folder.id, to: .time(target))
            #expect(report.isComplete, "\(report.notRestored)")
            #expect(try rawTree(outside) == outsideBefore)
            #expect(try rawTree(fixture.watched)["link"] == "link:a.txt")
            #expect(try lstatOf(fixture.path("d")).st_mode & S_IFMT == S_IFDIR)
            #expect(try contents(fixture.path("d/f.txt")) == "inside")
        }
    }

    @Test("names come back with their exact bytes: Unicode form and case", .safety("M42"))
    func exactNames() async throws {
        let composed = "caf\u{E9}.txt", decomposed = "cafe\u{301}.txt"
        try await StoreFixture.with(files: [composed: "c", "Readme.md": "r"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()
            try move(fixture.path(composed), fixture.path(decomposed))
            try move(fixture.path("Readme.md"), fixture.path("README.md"))
            try await fixture.captureAll(folder.id)
            #expect(try Set(names(in: fixture.watched)) == [Array(decomposed.utf8), Array("README.md".utf8)])
            let report = try await fixture.restore(folder.id, to: .time(target))
            #expect(report.isComplete, "\(report.notRestored)")
            #expect(try Set(names(in: fixture.watched)) == [Array(composed.utf8), Array("Readme.md".utf8)])
            try fixture.expectNoTemporaryItems()
        }
    }

    @Test("locked files are skipped unless unlocking is confirmed; then they are replaced and the folder lock is put back", .safety("M43"))
    func lockedItems() async throws {
        try await StoreFixture.with(files: ["a.txt": "a1", "box/b.txt": "b1"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()
            try fixture.write("a.txt", "a2")
            try fixture.write("box/b.txt", "b2")
            #expect(chflags(fixture.path("a.txt"), UInt32(UF_IMMUTABLE)) == 0)
            #expect(chflags(fixture.path("box"), UInt32(UF_IMMUTABLE)) == 0)
            defer {
                chflags(fixture.path("a.txt"), 0)
                chflags(fixture.path("box"), 0)
            }
            try await fixture.captureAll(folder.id)
            let scope = RestoreScope.paths(["a.txt", "box/b.txt"])
            let plan = try await fixture.plan(folder.id, scope, to: .time(target))
            #expect(plan.locked == 2)

            let skipped = try await fixture.restore(folder.id, scope, to: .time(target))
            #expect(Set(skipped.notRestored.map(\.path)) == ["a.txt", "box/b.txt"])
            #expect(try contents(fixture.path("a.txt")) == "a2")

            _ = fixture.later()
            let unlocked = try await fixture.restore(folder.id, scope, to: .time(target), unlock: true)
            #expect(unlocked.isComplete, "\(unlocked.notRestored)")
            #expect(try contents(fixture.path("a.txt")) == "a1")
            #expect(try contents(fixture.path("box/b.txt")) == "b1")
            #expect(try lstatOf(fixture.path("a.txt")).st_flags & UInt32(UF_IMMUTABLE) == 0)  // as it was then
            #expect(try lstatOf(fixture.path("box")).st_flags & UInt32(UF_IMMUTABLE) != 0)  // lock put back

            // The whole folder: the folder itself goes back to how it was then, unlocked.
            _ = fixture.later()
            let whole = try await fixture.restore(folder.id, to: .time(target), unlock: true)
            #expect(whole.isComplete, "\(whole.notRestored)")
            #expect(try lstatOf(fixture.path("box")).st_flags & UInt32(UF_IMMUTABLE) == 0)
        }
    }

    @Test("a file whose ACL denies deleting it is skipped like a locked one; with unlocking it is replaced and the undo puts the ACL back", .safety("M44"))
    func denyDeleteACL() async throws {
        try await StoreFixture.with(files: ["a.txt": "a1", "gone-later.txt": "g"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()
            try fixture.write("a.txt", "a2")
            try denyDelete(fixture.path("a.txt"))
            try remove(fixture.path("gone-later.txt"))
            try fixture.write("new.txt", "made later")
            try denyDelete(fixture.path("new.txt"))
            defer {
                _ = acl_set_link_np(fixture.path("a.txt"), ACL_TYPE_EXTENDED, acl_init(0))
                _ = acl_set_link_np(fixture.path("new.txt"), ACL_TYPE_EXTENDED, acl_init(0))
            }
            try await fixture.captureAll(folder.id)

            let plan = try await fixture.plan(folder.id, to: .time(target))
            #expect(Set(plan.actions.filter(\.locked).map(\.path)) == ["a.txt", "new.txt"])
            #expect(plan.actions.first { $0.path == "gone-later.txt" }?.locked == false)

            let skipped = try await fixture.restore(folder.id, to: .time(target))
            #expect(Set(skipped.notRestored.map(\.path)) == ["a.txt", "new.txt"])
            #expect(try contents(fixture.path("a.txt")) == "a2")
            #expect(aclText(fixture.path("a.txt"))?.contains("deny") == true)
            #expect(try contents(fixture.path("new.txt")) == "made later")
            #expect(try contents(fixture.path("gone-later.txt")) == "g")  // not locked: restored

            _ = fixture.later()
            let unlocked = try await fixture.restore(folder.id, to: .time(target), unlock: true)
            #expect(unlocked.isComplete, "\(unlocked.notRestored)")
            #expect(try contents(fixture.path("a.txt")) == "a1")
            #expect(aclText(fixture.path("a.txt")) == nil)  // as it was then
            #expect(access(fixture.path("new.txt"), F_OK) != 0)
            try fixture.expectNoTemporaryItems()

            // Undo: the saved versions come back with their "deny delete" ACLs.
            _ = fixture.later()
            let undo = try await fixture.restore(folder.id, to: .snapshot(unlocked.beforeSnapshot.id))
            #expect(undo.isComplete, "\(undo.notRestored)")
            #expect(try contents(fixture.path("a.txt")) == "a2")
            #expect(aclText(fixture.path("a.txt"))?.contains("deny") == true)
            #expect(aclText(fixture.path("new.txt"))?.contains("deny") == true)
        }
    }

    @Test("a read-only file is replaced; a file in a read-only folder is reported and left alone", .safety("M43"))
    func readOnly() async throws {
        try await StoreFixture.with(files: ["ro.txt": "r1", "shut/x.txt": "x1"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()
            try fixture.write("ro.txt", "r2")
            try fixture.write("shut/x.txt", "x2")
            #expect(chmod(fixture.path("ro.txt"), 0o444) == 0)
            #expect(chmod(fixture.path("shut"), 0o555) == 0)
            defer { chmod(fixture.path("shut"), 0o755) }
            try await fixture.captureAll(folder.id)
            let plan = try await fixture.plan(folder.id, .paths(["ro.txt", "shut/x.txt"]), to: .time(target))
            #expect(plan.cannot == [RestoreCannot(path: "shut/x.txt", reason: .readOnlyFolder)])
            let report = try await fixture.restore(folder.id, .paths(["ro.txt", "shut/x.txt"]), to: .time(target))
            #expect(try contents(fixture.path("ro.txt")) == "r1")
            #expect(try contents(fixture.path("shut/x.txt")) == "x2")
            #expect(report.notRestored.map(\.path) == ["shut/x.txt"])
        }
    }

    @Test("entries without a usable copy (missing, dataless, unreadable) are reported and the current files left alone", .safety("M46"))
    func unrestorableCopies() async throws {
        let evicted = Locked(true)
        let hooks = StoreTestHooks(isDataless: { $0 == "cloud.txt" && evicted.value })
        try await StoreFixture.with(hooks: hooks, files: ["lost.txt": "l1", "cloud.txt": "c1", "secret.txt": "s1"]) { fixture in
            #expect(chmod(fixture.path("secret.txt"), 0o000) == 0)
            let (folder, baseline) = try await fixture.store.watch(fixture.watched)
            #expect(chmod(fixture.path("secret.txt"), 0o644) == 0)
            evicted.value = false
            let snapshot = try #require(baseline.snapshot)
            try await fixture.journal.withWriter { db in
                try db.execute(sql: "UPDATE entries SET issue = 'missing_copy' WHERE snapshot_id = ? AND rel_path = 'lost.txt'",
                               arguments: [snapshot.id])
            }
            let target = fixture.markTarget()
            for name in ["lost.txt", "cloud.txt", "secret.txt"] { try fixture.write(name, "now") }
            try await fixture.captureAll(folder.id)
            let plan = try await fixture.plan(folder.id, to: .time(target))
            #expect(plan.actions.isEmpty)
            #expect(Set(plan.cannot.map(\.reason)) == [.missingCopy, .datalessThen, .unreadableThen])
            let report = try await fixture.restore(folder.id, to: .time(target))
            #expect(report.notRestored.count == 3)
            for name in ["lost.txt", "cloud.txt", "secret.txt"] { #expect(try contents(fixture.path(name)) == "now") }
        }
    }

    @Test("a time before the retention window is refused")
    func retention() async throws {
        try await StoreFixture.with(files: ["a.txt": "a"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()
            _ = fixture.later(40 * 86_400)
            await #expect {
                try await fixture.plan(folder.id, to: .time(target), tier: .pro)
            } throws: { error in
                if case RestoreProblem.outsideRetention = error { return true }
                return false
            }
        }
    }

    @Test("a time while AgentUndo was not running shows the gap warning", .safety("M22"))
    func gapWarning() async throws {
        try await StoreFixture.with(files: ["a.txt": "a"]) { fixture in
            _ = try await fixture.journal.beginRun()
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            try await fixture.journal.endRun()
            let inGap = fixture.later(3_600)
            _ = fixture.later(3_600)
            _ = try await fixture.journal.beginRun()
            try fixture.write("a.txt", "b")
            try await fixture.captureAll(folder.id)
            let plan = try await fixture.plan(folder.id, to: .time(inGap))
            let gap = try #require(plan.gapNotice)
            #expect(plan.notes.first == gap.message)
        }
    }

    @Test("kind changes: folder to file, file to folder, file to symlink; the path is replaced in one swap", .safety("M05", "M47"))
    func kindChanges() async throws {
        try await StoreFixture.with(files: ["was-dir/x.txt": "x", "was-file": "f", "was-file2": "g"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let then = try rawTree(fixture.watched)
            let target = fixture.markTarget()
            try remove(fixture.path("was-dir/x.txt"))
            #expect(rmdir(fixture.path("was-dir")) == 0)
            try fixture.write("was-dir", "now a file")
            try remove(fixture.path("was-file"))
            try fixture.write("was-file/inner.txt", "now a folder")
            try remove(fixture.path("was-file2"))
            #expect(symlink("somewhere", fixture.path("was-file2")) == 0)
            try await fixture.captureAll(folder.id)
            let now = try rawTree(fixture.watched)

            let report = try await fixture.restore(folder.id, to: .time(target))
            #expect(report.isComplete, "\(report.notRestored)")
            #expect(try rawTree(fixture.watched) == then)
            try await fixture.expectHistoryMatchesDisk(folder.id)
            _ = fixture.later()
            let undo = try await fixture.restore(folder.id, to: .snapshot(report.beforeSnapshot.id))
            #expect(undo.isComplete, "\(undo.notRestored)")
            #expect(try rawTree(fixture.watched) == now)
        }
    }

    @Test("a failed step leaves a partial report, the restore_incomplete alert and an undo that works", .safety("M48", "R3"))
    func injectedFailure() async throws {
        let hooks = StoreTestHooks(restoreError: { $0 == "b.txt" ? EIO : nil })
        try await StoreFixture.with(hooks: hooks, files: ["a.txt": "a1", "b.txt": "b1", "c.txt": "c1"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()
            for name in ["a.txt", "b.txt", "c.txt"] { try fixture.write(name, "2") }
            try await fixture.captureAll(folder.id)
            let report = try await fixture.restore(folder.id, to: .time(target))
            #expect(report.notRestored.map(\.path) == ["b.txt"])
            #expect(Set(report.restored) == ["a.txt", "c.txt"])
            #expect(try contents(fixture.path("a.txt")) == "a1")
            #expect(try contents(fixture.path("b.txt")) == "2")
            let alert = try #require(try await fixture.journal.alerts(.restoreIncomplete).first)
            #expect(alert.details["before_snapshot"] as? Int64 == report.beforeSnapshot.id)
            try fixture.expectNoTemporaryItems()
            try await fixture.expectHistoryMatchesDisk(folder.id)
        }
    }

    @Test("restore temporary names are always ignored, whatever the folder's rules", .safety("M50"))
    func temporaryPrefixIgnored() throws {
        let rules = try IgnoreRules("", caseSensitive: true)
        #expect(try rules.isIgnored(".agentundo-restore-ABC-1", isDirectory: false))
        #expect(try rules.isIgnored("src/.agentundo-restore-ABC-2/inner.txt", isDirectory: false))
        #expect(try !rules.isIgnored("src/agentundo-restore.txt", isDirectory: false))
    }

    @Test("a deleted file comes back with its permissions and its modification and creation dates", .safety("M02", "M72"))
    func deletedFileKeepsMetadata() async throws {
        try await StoreFixture.with(files: ["notes.txt": "keep me"]) { fixture in
            let path = fixture.path("notes.txt")
            #expect(chmod(path, 0o600) == 0)
            try setDates(path, modified: timespec(tv_sec: 1_650_000_000, tv_nsec: 111_222_333),
                         created: timespec(tv_sec: 1_550_000_000, tv_nsec: 444_555_666))
            let then = try lstatOf(path)
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()
            try remove(path)
            try await fixture.captureAll(folder.id)
            _ = fixture.later()

            let report = try await fixture.restore(folder.id, .paths(["notes.txt"]), to: .time(target))
            #expect(report.isComplete, "\(report.notRestored)")
            #expect(try contents(path) == "keep me")
            let now = try lstatOf(path)
            #expect(now.st_mode == then.st_mode)
            #expect(FileTime(now.st_mtimespec) == FileTime(then.st_mtimespec))
            #expect(FileTime(now.st_birthtimespec) == FileTime(then.st_birthtimespec))
            try await fixture.expectHistoryMatchesDisk(folder.id)
        }
    }

    @Test("a renamed file restored to before the rename: the old name is back and the new name is kept", .safety("M04"))
    func renameRestoredToBefore() async throws {
        try await StoreFixture.with(files: ["old.txt": "original", "other.txt": "o"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()
            #expect(rename(fixture.path("old.txt"), fixture.path("new.txt")) == 0)
            try fixture.write("new.txt", "original, then edited under its new name")
            try await fixture.captureAll(folder.id)
            _ = fixture.later()

            let report = try await fixture.restore(folder.id, .paths(["old.txt"]), to: .time(target))
            #expect(report.isComplete, "\(report.notRestored)")
            #expect(try contents(fixture.path("old.txt")) == "original")
            #expect(try contents(fixture.path("new.txt")) == "original, then edited under its new name")
            try await fixture.expectHistoryMatchesDisk(folder.id)
        }
    }

    @Test("Rule 1: watching, captures, a full rescan, rule changes, a dry run and cleanup never change the watched folder (ctime included)",
          .safety("R1"))
    func rule1_onlyRestoresChangeTheFolder() async throws {
        try await StoreFixture.with(files: ["a.txt": "a1", "keep.txt": "k", "shut/x.txt": "x", "src/main.swift": "print(1)",
                                            "node_modules/pkg/index.js": "ignored"]) { fixture in
            try setExtendedAttribute(fixture.path("a.txt"), "com.example.tag", Data("t".utf8))
            #expect(symlink("a.txt", fixture.path("link")) == 0)
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            fixture.clock.advance(by: 86_400)
            try fixture.write("a.txt", "a2")
            #expect(chflags(fixture.path("keep.txt"), UInt32(UF_IMMUTABLE)) == 0)
            #expect(chmod(fixture.path("shut"), 0o555) == 0)
            defer {
                chflags(fixture.path("keep.txt"), 0)
                chmod(fixture.path("shut"), 0o755)
            }
            try await fixture.captureAll(folder.id)
            let before = try statTree(fixture.watched)

            // Everything the engine does to a watched folder short of a confirmed restore.
            fixture.clock.advance(by: 60)
            _ = try await fixture.store.rescan(folder: folder.id, eventID: nil, deviceUUID: nil)
            _ = try await fixture.store.capture(folder: folder.id, paths: ["a.txt", "shut", "src", "link"])
            _ = try await fixture.store.setIgnoreRules(folder.ignoreRules + "\n*.swift\n", folder: folder.id)
            _ = try await fixture.store.setIgnoreRules(folder.ignoreRules, folder: folder.id)
            _ = try await fixture.plan(folder.id, to: .snapshot(try #require(try await fixture.journal.snapshots(folder: folder.id).first).id))
            fixture.clock.advance(by: 31 * 86_400)
            let cleanup = try await fixture.store.cleanup(license: .confirmed(.pro))
            #expect(cleanup.deletedCopies >= 1)

            #expect(try statTree(fixture.watched) == before)
            try await fixture.expectHistoryMatchesDisk(folder.id)
        }
    }
}

/// `lstat` of everything below `root` (ignored items included): any change, even of ctime, shows.
func statTree(_ root: String) throws -> [String: [Int64]] {
    var result: [String: [Int64]] = [:]
    for path in try rawTree(root).keys {
        let info = try lstatOf(root + "/" + path)
        result[path] = [Int64(info.st_ino), Int64(info.st_size), Int64(info.st_mode), Int64(info.st_flags),
                        Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec),
                        Int64(info.st_ctimespec.tv_sec), Int64(info.st_ctimespec.tv_nsec)]
    }
    let info = try lstatOf(root)
    result[""] = [Int64(info.st_ctimespec.tv_sec), Int64(info.st_ctimespec.tv_nsec)]
    return result
}

/// Gives `path` an ACL that allows reading to everyone (unlike "deny delete", it does not stop the
/// file from being replaced).
func allowReadACL(_ path: String) throws {
    let text = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow:read\n"
    guard let acl = acl_from_text(text) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL) }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    guard acl_set_link_np(path, ACL_TYPE_EXTENDED, acl) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

/// A value a test hook reads while a test changes it.
final class Locked<Value: Sendable>: Sendable {
    private let state: OSAllocatedUnfairLock<Value>
    init(_ value: Value) { state = OSAllocatedUnfairLock(initialState: value) }
    var value: Value {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}

@Suite("Restore with the watcher running", .temporaryAPFSVolume(sizeMegabytes: 300), .timeLimit(.minutes(5)))
struct RestoreWatcherTests {
    /// Starts a watcher on real FSEvents and waits until the baseline and its rescan are absorbed.
    private func watching(_ fixture: StoreFixture, timing: WatchTiming = fastTiming) async throws -> (Watcher, Folder) {
        let watcher = Watcher(store: fixture.store, timing: timing)
        let (folder, _) = try await watcher.watch(fixture.watched)
        try await watcher.flush(folder: folder.id)
        var last = -1
        try await waitUntil("watcher quiet") {
            let captures = await watcher.status(of: folder.id)?.captures ?? 0
            defer { last = captures }
            if captures != last { return false }
            try await Task.sleep(for: .seconds(1))
            return await watcher.status(of: folder.id)?.captures == captures
        }
        return (watcher, folder)
    }

    @Test("dry run with and without pending changes: the pending ones may be recorded, but nothing changes on disk and no restore records are written", .safety("M37", "R1"),
          arguments: [false, true])
    func dryRun(pending: Bool) async throws {
        try await StoreFixture.with(files: ["a.txt": "a1", "dir/b.txt": "b1"]) { fixture in
            let slow = WatchTiming(quiet: .seconds(60), maximumDelay: .seconds(120))
            let (watcher, folder) = try await watching(fixture, timing: slow)
            let target = fixture.markTarget()
            try fixture.write("a.txt", "a2")
            try await waitUntil("a2 recorded") {
                try await watcher.flush(folder: folder.id)
                return try await fixture.journal.history(of: "a.txt").count == 2
            }
            if pending { try fixture.write("pending.txt", "not recorded yet") }
            let disk = try statTree(fixture.watched)
            let snapshots = try await fixture.journal.allSnapshots()

            let plan = try await watcher.planRestore(folder: folder.id, scope: .folder, at: .time(target), tier: .pro)
            #expect(plan.actions.map(\.path).sorted() == (pending ? ["a.txt", "pending.txt"] : ["a.txt"]))
            #expect(try statTree(fixture.watched) == disk)
            // The flush may have recorded the pending change, as the watcher would anyway: only as a
            // change, never as anything a restore writes.
            let after = try await fixture.journal.allSnapshots()
            #expect(Array(after.prefix(snapshots.count)) == snapshots)
            #expect(after.dropFirst(snapshots.count).allSatisfy { $0.trigger == .change || $0.trigger == .rescan })
            #expect(after.count <= snapshots.count + (pending ? 1 : 0))
            #expect(try await fixture.journal.pendingRestoreCount() == 0)
            await watcher.stop()
        }
    }

    @Test("a restore under a running watcher records no temporary paths, and nothing more over the next 5 s", .safety("M50"))
    func noTemporaryPathsRecorded() async throws {
        try await StoreFixture.with(files: ["a.txt": "a1", "was-file": "f", "dir/c.txt": "c1"]) { fixture in
            let (watcher, folder) = try await watching(fixture)
            let target = fixture.markTarget()
            try fixture.write("a.txt", "a2")
            try remove(fixture.path("was-file"))
            try fixture.write("was-file/inner.txt", "now a folder")
            try fixture.write("new.txt", "new")
            try await watcher.flush(folder: folder.id)

            let plan = try await watcher.planRestore(folder: folder.id, scope: .folder, at: .time(target), tier: .pro)
            let report = try await watcher.restore(plan, confirmation: RestoreConfirmation(
                planHash: plan.hash, allowDeletes: true, unlockLocked: false, initiator: .app), tier: .pro)
            #expect(report.isComplete, "\(report.notRestored)")
            let count = try await fixture.journal.allSnapshots().count

            try await Task.sleep(for: .seconds(5))
            try await watcher.flush(folder: folder.id)
            let snapshots = try await fixture.journal.allSnapshots()
            #expect(snapshots.count == count, "\(snapshots.dropFirst(count).map(\.trigger))")
            let temporary = try await fixture.journal.withReader {
                try String.fetchAll($0, sql: "SELECT rel_path FROM entries WHERE rel_path LIKE '%.agentundo-restore-%'")
            }
            #expect(temporary.isEmpty, "\(temporary)")
            try fixture.expectNoTemporaryItems()
            try await fixture.expectHistoryMatchesDisk(folder.id)
            await watcher.stop()
        }
    }
}
