import Darwin
import Foundation
import Testing
@testable import UndoKit
import UndoTestSupport

/// Sets the item's ACL from text (not following a symlink); an empty list of entries removes it.
private func setACL(_ path: String, entries: [String]) throws {
    let text = "!#acl 1\n" + entries.map { $0 + "\n" }.joined()
    guard let acl = entries.isEmpty ? acl_init(0) : acl_from_text(text) else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EINVAL)
    }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    guard acl_set_link_np(path, ACL_TYPE_EXTENDED, acl) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

private let everyoneRead = "group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow:read"
private let everyoneWrite = "group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:allow:write"
// acl_from_text refuses folder permission names (list, search, add_file: EINVAL); read and write
// are the same bits on a folder.

/// The ACL's entries as text, nil if it has none.
private func aclEntries(_ path: String) -> String? {
    guard let text = aclText(path) else { return nil }
    let lines = text.split(separator: "\n").dropFirst()  // "!#acl 1"
    return lines.isEmpty ? nil : lines.joined(separator: "\n")
}

private func setAttribute(_ path: String, _ name: String, _ value: String) throws {
    try setExtendedAttribute(path, name, Data(value.utf8))
}

/// Finder tags as Finder writes them (measured: both attributes).
private func setFinderTags(_ path: String) throws {
    var info = [UInt8](repeating: 0, count: 32)
    info[9] = 0x0C  // label color bits, as Finder sets them for a red tag
    try setExtendedAttribute(path, "com.apple.FinderInfo", Data(info))
    try setExtendedAttribute(path, "com.apple.metadata:_kMDItemUserTags",
                             try PropertyListSerialization.data(fromPropertyList: ["Red\n6"], format: .binary, options: 0))
}

@Suite("Restoring extended attributes and ACLs", .temporaryAPFSVolume(sizeMegabytes: 300), .timeLimit(.minutes(5)))
struct RestoreMetadataTests {
    @Test("folders get back exactly their extended attributes and ACL: added, changed and removed ones, Finder tags included; system-maintained attributes are neither listed nor touched",
          .safety("M82", "R5"))
    func folders() async throws {
        try await StoreFixture.with(files: ["changed/a.txt": "a", "plain/b.txt": "b", "hadacl/c.txt": "c", "opened/d.txt": "d",
                                            "tagged/e.txt": "e"]) { fixture in
            let changed = fixture.path("changed"), plain = fixture.path("plain"), hadACL = fixture.path("hadacl")
            let opened = fixture.path("opened"), tagged = fixture.path("tagged")
            try setAttribute(changed, "com.example.one", "one then")
            try setAttribute(changed, "com.example.two", "two then")
            try setACL(changed, entries: [everyoneRead])
            try setACL(hadACL, entries: [everyoneRead, everyoneWrite])
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()
            let thenChanged = try extendedAttributes(changed), thenTagged = try extendedAttributes(tagged)
            let thenChangedACL = aclEntries(changed), thenHadACL = aclEntries(hadACL)
            #expect(thenChangedACL != nil && thenHadACL != nil)

            _ = fixture.later()
            try setAttribute(changed, "com.example.one", "one now")  // changed
            #expect(removexattr(changed, "com.example.two", XATTR_NOFOLLOW) == 0)  // removed
            try setAttribute(changed, "com.example.three", "three")  // added
            try setACL(changed, entries: [everyoneRead, everyoneWrite])
            try setAttribute(plain, "com.example.added", "x")
            try setACL(plain, entries: [everyoneRead])
            try setACL(hadACL, entries: [])
            try setFinderTags(tagged)
            try setAttribute(opened, "com.apple.lastuseddate#PS", "opened")  // as macOS writes on open
            try await fixture.captureAll(folder.id)
            _ = fixture.later()

            let plan = try await fixture.plan(folder.id, to: .time(target))
            let details = Dictionary(uniqueKeysWithValues: plan.actions.map { ($0.path, $0.details) })
            #expect(details["changed"] == ["extended attributes", "ACL"])
            #expect(details["plain"] == ["extended attributes", "ACL"])
            #expect(details["hadacl"] == ["ACL"])
            #expect(details["tagged"] == ["extended attributes"])
            #expect(details["opened"] == nil, "a system-maintained attribute is not a change: \(details)")
            #expect(Set(plan.actions.map(\.kind)) == [.metadata])

            let report = try await fixture.restore(folder.id, to: .time(target))
            #expect(report.isComplete, "\(report.notRestored)")
            #expect(try extendedAttributes(changed) == thenChanged)
            #expect(aclEntries(changed) == thenChangedACL)
            #expect(try extendedAttributes(plain).isEmpty)
            #expect(aclEntries(plain) == nil)
            #expect(aclEntries(hadACL) == thenHadACL)
            #expect(try extendedAttributes(tagged) == thenTagged)
            #expect(try extendedAttributes(opened)["com.apple.lastuseddate#PS"] == Data("opened".utf8), "left as it is")
            try await fixture.expectHistoryMatchesDisk(folder.id)
        }
    }

    @Test("a file whose only change is its extended attributes or ACL gets back exactly the ones it had: added, changed and removed; one only opened (a system attribute) is not listed",
          .safety("M82", "M35", "R5"))
    func filesWithOnlyMetadataChanged() async throws {
        try await StoreFixture.with(files: ["x.txt": "x", "acl.txt": "acl", "bare.txt": "bare", "opened.txt": "opened"]) { fixture in
            let x = fixture.path("x.txt"), acl = fixture.path("acl.txt"), bare = fixture.path("bare.txt")
            let opened = fixture.path("opened.txt")
            try setAttribute(x, "com.example.one", "one then")
            try setAttribute(x, "com.example.two", "two then")
            try setACL(acl, entries: [everyoneRead])
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()
            let thenX = try extendedAttributes(x), thenACL = aclEntries(acl)

            _ = fixture.later()
            try setAttribute(x, "com.example.one", "one now")
            #expect(removexattr(x, "com.example.two", XATTR_NOFOLLOW) == 0)
            try setAttribute(x, "com.example.three", "three")
            try setACL(acl, entries: [])
            try setACL(bare, entries: [everyoneWrite])
            try setAttribute(bare, "com.example.added", "added")
            try setAttribute(opened, "com.apple.lastuseddate#PS", "opened")
            try await fixture.captureAll(folder.id)
            _ = fixture.later()

            let plan = try await fixture.plan(folder.id, to: .time(target))
            let details = Dictionary(uniqueKeysWithValues: plan.actions.map { ($0.path, $0.details) })
            #expect(details["x.txt"] == ["extended attributes"])
            #expect(details["acl.txt"] == ["ACL"])
            #expect(details["bare.txt"] == ["extended attributes", "ACL"])
            #expect(details["opened.txt"] == nil, "only opened: \(details)")

            let report = try await fixture.restore(folder.id, to: .time(target))
            #expect(report.isComplete, "\(report.notRestored)")
            #expect(try extendedAttributes(x) == thenX)
            #expect(aclEntries(acl) == thenACL && thenACL != nil)
            #expect(aclEntries(bare) == nil)
            #expect(try extendedAttributes(bare).isEmpty)
            #expect(try contents(x) == "x" && contents(bare) == "bare")
            try await fixture.expectHistoryMatchesDisk(folder.id)
        }
    }

    @Test("a folder's extended attribute changed after the preview: the restore refuses and writes nothing",
          .safety("M82", "M38"))
    func folderChangedAfterThePreview() async throws {
        try await StoreFixture.with(files: ["dir/a.txt": "a1", "other/b.txt": "b"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            let target = fixture.markTarget()
            try fixture.write("dir/a.txt", "a2")
            try await fixture.captureAll(folder.id)
            let plan = try await fixture.plan(folder.id, to: .time(target))
            #expect(plan.actions.map(\.path) == ["dir/a.txt"])
            try setAttribute(fixture.path("other"), "com.example.late", "after the preview")
            await #expect(throws: RestoreProblem.planChanged) {
                try await fixture.store.restore(plan, confirmation: RestoreConfirmation(
                    planHash: plan.hash, allowDeletes: true, unlockLocked: false, initiator: .cliTerminal), tier: .pro)
            }
            #expect(try contents(fixture.path("dir/a.txt")) == "a2")
            #expect(try extendedAttributes(fixture.path("other"))["com.example.late"] == Data("after the preview".utf8))
        }
    }
}
