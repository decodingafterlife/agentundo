import Darwin
import Foundation
import Testing
import UndoTestSupport
@testable import UndoKit

/// The planner on its own, with metadata a test user cannot create on disk (system locks, items of
/// another owner): it is pure, so the state at the target time and the disk are given directly.
@Suite("Restore planner", .timeLimit(.minutes(5)))
struct RestorePlannerTests {
    private static let user = geteuid()
    private static let otherUser: uid_t = user == 501 ? 502 : 501
    private static let folder = Folder(id: 1, uuid: "F", path: "/watched", caseSensitive: false, deviceUUID: nil,
                                       rootInode: 2, lastEventID: nil, paused: false, addedAt: Date(timeIntervalSince1970: 0),
                                       ignoreRules: "")
    private static let snapshot = Snapshot(id: 7, uuid: "S", folderID: 1, createdAt: Date(timeIntervalSince1970: 100),
                                           trigger: .baseline, label: nil, sessionID: nil, agent: nil)

    /// What `path` was at the target time: a file with a copy, or a folder.
    private static func entry(_ path: String, _ kind: EntryKind = .file, id: Int64 = 1) -> Entry {
        Entry(id: id, snapshotID: snapshot.id, folderID: 1, relativePath: path, pathKey: path, kind: kind,
              movedFrom: nil, movedTo: nil, inode: 100, size: 1, mode: kind == .dir ? 0o40755 : 0o100644,
              bsdFlags: 0, mtime: FileTime(seconds: 1, nanoseconds: 0), btime: FileTime(seconds: 1, nanoseconds: 0),
              ctime: FileTime(seconds: 1, nanoseconds: 0), linkTarget: nil,
              storedPath: kind == .dir ? "F/S/\(path)" : "F/S/\(path)", issue: nil, supersededAt: nil)
    }

    /// What is on disk now, with the given flags and owner.
    private static func item(_ path: String, _ kind: EntryKind = .file, flags: UInt32 = 0, owner: uid_t = user,
                             mode: mode_t? = nil, inode: UInt64 = 200) -> RestoreCurrentItem {
        var info = stat()
        info.st_ino = inode
        info.st_size = 2
        info.st_mode = mode ?? (kind == .dir ? S_IFDIR | 0o755 : S_IFREG | 0o644)
        info.st_flags = flags
        info.st_uid = owner
        info.st_mtimespec = timespec(tv_sec: 2, tv_nsec: 0)
        info.st_ctimespec = timespec(tv_sec: 2, tv_nsec: 0)
        return RestoreCurrentItem(path: path, info, kind: kind)
    }

    private static func plan(then: [Entry], now: [RestoreCurrentItem], root: RestoreCurrentItem = item("", .dir)) -> RestorePlan {
        var disk = RestoreDisk(root: root)
        for item in now { disk.items[item.path] = item }
        return RestorePlanner.plan(RestorePlanner.Input(
            folder: folder, scope: .folder, point: .snapshot(snapshot.id), targetSnapshot: snapshot,
            targetTime: snapshot.createdAt, target: Dictionary(uniqueKeysWithValues: then.map { ($0.pathKey, $0) }),
            latest: [:], disk: disk, rootKeys: nil, gapNotice: nil, user: user))
    }

    @Test("a file locked by the system (schg or sappnd) is never replaced or deleted, and is reported", .safety("M45"))
    func systemLockedItems() {
        for flag in [UInt32(SF_IMMUTABLE), UInt32(SF_APPEND)] {
            let plan = Self.plan(then: [Self.entry("a.txt")],
                                 now: [Self.item("a.txt", flags: flag), Self.item("new.txt", flags: flag)])
            #expect(plan.actions.isEmpty)
            #expect(plan.cannot == [RestoreCannot(path: "a.txt", reason: .systemLocked),
                                    RestoreCannot(path: "new.txt", reason: .systemLocked)])
        }
    }

    @Test("nothing is created, replaced or deleted in a folder locked by the system", .safety("M45"))
    func inSystemLockedFolder() {
        let plan = Self.plan(then: [Self.entry("box", .dir, id: 1), Self.entry("box/a.txt", id: 2), Self.entry("box/b.txt", id: 3)],
                             now: [Self.item("box", .dir, flags: UInt32(SF_IMMUTABLE), inode: 300),
                                   Self.item("box/a.txt"), Self.item("box/new.txt", inode: 201)])
        #expect(!plan.actions.contains { $0.path.hasPrefix("box/") })
        #expect(Set(plan.cannot.map(\.path)) == ["box", "box/a.txt", "box/b.txt", "box/new.txt"])
        #expect(Set(plan.cannot.map(\.reason)) == [.systemLocked])
    }

    @Test("items of another owner, or in a folder of another owner, are never changed, and are reported", .safety("M45"))
    func otherOwner() {
        let plan = Self.plan(then: [Self.entry("theirs.txt", id: 1), Self.entry("shared", .dir, id: 2), Self.entry("shared/x.txt", id: 3)],
                             now: [Self.item("theirs.txt", owner: Self.otherUser),
                                   Self.item("later.txt", owner: Self.otherUser, inode: 201),
                                   Self.item("shared", .dir, owner: Self.otherUser, inode: 300),
                                   Self.item("shared/x.txt", inode: 202)])
        #expect(plan.actions.isEmpty, "\(plan.actions.map(\.path))")
        #expect(Set(plan.cannot.map(\.path)) == ["theirs.txt", "later.txt", "shared", "shared/x.txt"])
        #expect(Set(plan.cannot.map(\.reason)) == [.otherOwner])
    }

    @Test("a folder created after the time that holds a system-locked file is kept, while the rest of it is deleted", .safety("M45"))
    func systemLockedInsideDeletedFolder() {
        let plan = Self.plan(then: [],
                             now: [Self.item("later", .dir, inode: 300), Self.item("later/locked.txt", flags: UInt32(SF_IMMUTABLE)),
                                   Self.item("later/plain.txt", inode: 201)])
        #expect(plan.actions.map(\.path) == ["later/plain.txt"])
        #expect(plan.cannot == [RestoreCannot(path: "later", reason: .keepsItems),
                                RestoreCannot(path: "later/locked.txt", reason: .systemLocked)])
    }

    @Test("a folder of another owner that would become a file keeps its contents and is reported", .safety("M45"))
    func otherOwnerFolderKindChange() {
        let plan = Self.plan(then: [Self.entry("x")],
                             now: [Self.item("x", .dir, owner: Self.otherUser, inode: 300), Self.item("x/in.txt", inode: 201)])
        #expect(!plan.actions.contains { $0.path == "x" || $0.removedWithParent })
        #expect(plan.cannot.contains(RestoreCannot(path: "x", reason: .otherOwner)))
    }

    @Test("user locks and a \u{201C}deny delete\u{201D} ACL only mark an action as locked; system locks make it impossible", .safety("M45"))
    func userLocksAreConfirmable() {
        var denied = Self.item("acl.txt", inode: 202)
        denied.deniesDelete = true
        let plan = Self.plan(then: [Self.entry("u.txt", id: 1), Self.entry("acl.txt", id: 2)],
                             now: [Self.item("u.txt", flags: UInt32(UF_IMMUTABLE)), denied])
        #expect(plan.actions.map(\.path) == ["acl.txt", "u.txt"])
        #expect(plan.actions.allSatisfy { $0.locked })
        #expect(plan.cannot.isEmpty)
        #expect(plan.locked == 2)
    }
}
