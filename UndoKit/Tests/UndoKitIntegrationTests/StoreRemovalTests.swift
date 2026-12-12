import Darwin
import Foundation
import Testing
@testable import UndoKit
import UndoTestSupport

/// What a file looks like from outside, including its change time, which any change to its flags,
/// mode or ACL would move.
private struct Fingerprint: Equatable {
    var flags: UInt32
    var mode: mode_t
    var ctime: FileTime
    var hash: String
    var acl: String?

    init(_ path: String) throws {
        let info = try lstatOf(path)
        flags = info.st_flags
        mode = info.st_mode
        ctime = FileTime(info.st_ctimespec)
        hash = try hashOf(path)
        acl = aclText(path)
    }
}

@Suite("Removing locked store copies", .temporaryAPFSVolume, .timeLimit(.minutes(5)))
struct StoreRemovalTests {
    /// A watched folder whose `real.txt` is `uchg` with a "deny delete" ACL, linked to from two
    /// symlinks (absolute and relative), and a read-only folder holding a file whose ACL denies delete.
    private static func lockedFolder(_ fixture: StoreFixture) throws {
        try fixture.write("real.txt", "the original")
        try denyDelete(fixture.path("real.txt"))
        #expect(chflags(fixture.path("real.txt"), UInt32(UF_IMMUTABLE)) == 0)
        #expect(symlink(fixture.path("real.txt"), fixture.path("link-absolute")) == 0)
        #expect(symlink("real.txt", fixture.path("link-relative")) == 0)
        try fixture.write("locked-dir/inner.txt", "inner")
        try denyDelete(fixture.path("locked-dir/inner.txt"))
        #expect(chmod(fixture.path("locked-dir"), 0o555) == 0)
    }

    /// Locks the stored symlinks themselves: `uchg` on the link, not its target. (APFS keeps no ACL
    /// on a symlink.)
    private static func lockLinks(_ paths: [String]) throws {
        for path in paths {
            #expect(lchflags(path, UInt32(UF_IMMUTABLE)) == 0)
            #expect(try lstatOf(path).st_flags & UInt32(UF_IMMUTABLE) != 0)
        }
    }

    @Test("cleanup deletes uchg, ACL-protected and read-only copies; the files their symlinks point to are untouched", .safety("M60", "M61", "R1"))
    func cleanupUnlocksWithoutFollowing() async throws {
        try await StoreFixture.with { fixture in
            try Self.lockedFolder(fixture)
            let (folder, baseline) = try await fixture.store.watch(fixture.watched)
            let tree = try await fixture.tree(folder.id, at: try #require(baseline.snapshot))
            let links = try ["link-absolute", "link-relative"].map { try fixture.copy(tree, $0) }
            try Self.lockLinks(links)
            let realCopy = try fixture.copy(tree, "real.txt")
            let real = try Fingerprint(fixture.path("real.txt"))
            let realCopyBefore = try Fingerprint(realCopy)

            // Delete everything but real.txt, record it, and let the copies age out.
            for name in ["link-absolute", "link-relative"] { #expect(unlink(fixture.path(name)) == 0) }
            #expect(chmod(fixture.path("locked-dir"), 0o755) == 0)
            #expect(acl_set_link_np(fixture.path("locked-dir/inner.txt"), ACL_TYPE_EXTENDED, acl_init(0)) == 0)
            try FileManager.default.removeItem(atPath: fixture.path("locked-dir"))
            _ = try await fixture.store.capture(folder: folder.id, paths: ["link-absolute", "link-relative", "locked-dir"])
            fixture.clock.advance(by: 31 * 86_400)
            let pruned = try await fixture.journal.prune(tier: .pro)
            #expect(Set(pruned.deletableStoredPaths.map { $0.split(separator: "/").dropFirst(2).joined(separator: "/") })
                    == ["link-absolute", "link-relative", "locked-dir", "locked-dir/inner.txt"])

            let (deleted, kept) = try await fixture.journal.completePendingDeletions(fixture.layout)
            #expect(deleted >= 3 && kept.isEmpty)  // the emptied folder copy may go with its last file
            for link in links { #expect(!(try StoreFiles.existsBlocking(link))) }
            #expect(!(try StoreFiles.existsBlocking(fixture.layout.path(of: "\(folder.uuid)/\(baseline.snapshot!.uuid)/locked-dir"))))
            #expect(try Fingerprint(fixture.path("real.txt")) == real)
            #expect(try Fingerprint(realCopy) == realCopyBefore)
        }
    }

    @Test("the startup check removes an interrupted snapshot full of locked copies without following its symlinks", .safety("M60", "M61"))
    func startupCheckUnlocksWithoutFollowing() async throws {
        let fixture = try await StoreFixture()
        try Self.lockedFolder(fixture)
        let real = try Fingerprint(fixture.path("real.txt"))
        let journal = fixture.journal
        let folder = try await journal.addFolder(path: fixture.watched, caseSensitive: false)
        let pending = try await journal.beginSnapshot(folder: folder.id)
        let partial = try await StoreFiles.makePartialDirectory(pending, in: fixture.layout)
        for name in ["real.txt", "link-absolute", "link-relative", "locked-dir"] {
            #expect(clonefile(fixture.path(name), partial + "/" + name, UInt32(CLONE_NOFOLLOW | CLONE_ACL)) == 0, "\(name)")
        }
        try Self.lockLinks([partial + "/link-absolute", partial + "/link-relative"])
        #expect(try lstatOf(partial + "/real.txt").st_flags & UInt32(UF_IMMUTABLE) != 0)
        try await journal.close()  // the agent dies here

        let restarted = try await HistoryStartup.open(locations: fixture.locations, clock: fixture.clock)
        #expect(restarted.store.removedIncompleteSnapshots == [pending.uuid])
        #expect(!(try StoreFiles.existsBlocking(partial)))
        #expect(try Fingerprint(fixture.path("real.txt")) == real)
        try await restarted.journal.close()
    }

    @Test("a folder copy keeps its own mode, flags and ACL after a copy inside it is deleted", .safety("M60"))
    func parentRelocked() async throws {
        try await StoreFixture.with(files: ["ro/a.txt": "a", "ro/b.txt": "b"]) { fixture in
            try denyDelete(fixture.path("ro"))
            #expect(chmod(fixture.path("ro"), 0o555) == 0)
            let (folder, baseline) = try await fixture.store.watch(fixture.watched)
            let tree = try await fixture.tree(folder.id, at: try #require(baseline.snapshot))
            let roCopy = try fixture.copy(tree, "ro")
            let before = (try lstatOf(roCopy).st_mode, aclText(roCopy))
            #expect(before.0 & 0o777 == 0o555 && before.1 != nil)

            #expect(chmod(fixture.path("ro"), 0o755) == 0)
            #expect(unlink(fixture.path("ro/a.txt")) == 0)
            #expect(chmod(fixture.path("ro"), 0o555) == 0)
            _ = try await fixture.store.capture(folder: folder.id, paths: ["ro/a.txt"])
            fixture.clock.advance(by: 31 * 86_400)
            _ = try await fixture.journal.prune(tier: .pro)
            let (deleted, _) = try await fixture.journal.completePendingDeletions(fixture.layout)
            #expect(deleted == 1)
            #expect(!FileManager.default.fileExists(atPath: roCopy + "/a.txt"))
            #expect(FileManager.default.fileExists(atPath: roCopy + "/b.txt"))
            #expect((try lstatOf(roCopy).st_mode, aclText(roCopy)) == before)
        }
    }
}
