import Darwin
import Foundation
import Testing
@testable import UndoKit
import UndoTestSupport

/// Renames a path with Darwin (exact bytes), failing the test if it fails.
func move(_ from: String, _ to: String) throws {
    guard rename(from, to) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

func remove(_ path: String) throws {
    guard unlink(path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

func append(_ path: String, _ text: String) throws {
    let fd = open(path, O_WRONLY | O_APPEND)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    let bytes = Array(text.utf8)
    guard Darwin.write(fd, bytes, bytes.count) == bytes.count else { throw POSIXError(.EIO) }
}

extension StoreFixture {
    /// Checks that the newest recorded state of the folder is exactly what is on disk.
    func expectHistoryMatchesDisk(_ folder: FolderID, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await UndoKitIntegrationTests.expectHistoryMatchesDisk(journal: journal, folder: folder, watched: watched, layout: layout,
                                           sourceLocation: sourceLocation)
    }
}

/// Checks that the newest recorded state of a folder is exactly what is on disk: the same paths
/// (exact bytes) and kinds, and for files, a copy with the same content.
func expectHistoryMatchesDisk(journal: Journal, folder: FolderID, watched: String, layout: StoreLayout,
                              sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let rules = try IgnoreRules(IgnoreRules.defaultText, caseSensitive: false)
    let disk = try await offPool { try diskTree(watched, rules: rules) }
    guard let latest = try await journal.withReader({ try Int64.fetchOne($0, sql: "SELECT max(id) FROM snapshots") }) else {
        Issue.record("nothing recorded", sourceLocation: sourceLocation)
        return
    }
    let recorded = try await journal.tree(folder: folder, at: latest)
    #expect(Set(recorded.map { Array($0.relativePath.utf8) }) == Set(disk.keys.map { Array($0.utf8) }),
            "recorded \(recorded.map(\.relativePath).sorted()) vs disk \(disk.keys.sorted())", sourceLocation: sourceLocation)
    for entry in recorded {
        guard let kind = disk[entry.relativePath] else { continue }
        #expect(entry.kind == kind, "\(entry.relativePath)", sourceLocation: sourceLocation)
        guard kind == .file else { continue }
        guard let stored = entry.storedPath else {
            Issue.record("no copy of \(entry.relativePath)", sourceLocation: sourceLocation)
            continue
        }
        let copy = layout.path(of: stored), original = watched + "/" + entry.relativePath
        let (a, b) = try await offPool { (try hashOf(copy), try hashOf(original)) }
        #expect(a == b, "content of \(entry.relativePath)", sourceLocation: sourceLocation)
    }
}

/// Every non-ignored item below `root`, by relative path (exact bytes, read with Darwin).
func diskTree(_ root: String, rules: IgnoreRules) throws -> [String: EntryKind] {
    var result: [String: EntryKind] = [:]
    func walk(_ relative: String) throws {
        let directory = relative.isEmpty ? root : root + "/" + relative
        guard let stream = opendir(directory) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { closedir(stream) }
        for name in StoreFiles.readNames(stream) {
            let path = relative.isEmpty ? name : relative + "/" + name
            var info = stat()
            guard lstat(root + "/" + path, &info) == 0 else { continue }
            let isDirectory = info.st_mode & S_IFMT == S_IFDIR
            if try rules.isIgnored(path, isDirectory: isDirectory) { continue }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                result[path] = .dir
                try walk(path)
            case S_IFLNK: result[path] = .symlink
            case S_IFREG: result[path] = .file
            default: break
            }
        }
    }
    try walk("")
    return result
}

@Suite("Renames and exact names in captures", .temporaryAPFSVolume(sizeMegabytes: 300), .timeLimit(.minutes(5)))
struct RenamePairingTests {
    @Test("a renamed file is a deletion with movedTo and a new entry with movedFrom, with its own new clone", .safety("M12"))
    func fileRename() async throws {
        try await StoreFixture.with(files: ["old.txt": "contents", "keep.txt": "same"]) { fixture in
            let (folder, baseline) = try await fixture.store.watch(fixture.watched)
            let before = try await fixture.entry(folder.id, baseline, "old.txt")
            try move(fixture.path("old.txt"), fixture.path("new.txt"))
            let result = try await fixture.store.capture(folder: folder.id, paths: ["old.txt", "new.txt"])
            #expect(result.renames == 1 && result.copied == 1)
            let recorded = try await fixture.recorded(result)
            let gone = try #require(recorded["old.txt"]), moved = try #require(recorded["new.txt"])
            #expect(gone.kind == .deleted && gone.movedTo == "new.txt")
            #expect(moved.kind == .file && moved.movedFrom == "old.txt" && moved.inode == before.inode)
            // Always a new clone, never the old copy: the rename changed the file's ctime.
            #expect(moved.storedPath != before.storedPath)
            #expect(moved.storedPath?.contains(result.snapshot?.uuid ?? "?") == true)
            #expect(try String(contentsOfFile: fixture.copyPath(moved), encoding: .utf8) == "contents")
            try await fixture.expectHistoryMatchesDisk(folder.id)
        }
    }

    @Test("a renamed folder pairs itself and every item inside it", .safety("M12"))
    func folderRename() async throws {
        try await StoreFixture.with { fixture in
            for index in 0..<200 { try fixture.write("lib/sub\(index % 4)/f\(index).txt", "file \(index)") }
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            try move(fixture.path("lib"), fixture.path("vendor"))
            let result = try await fixture.store.capture(folder: folder.id, paths: ["lib", "vendor"])
            #expect(result.renames == 1 + 4 + 200)
            let recorded = try await fixture.recorded(result)
            #expect(recorded["vendor/sub1/f1.txt"]?.movedFrom == "lib/sub1/f1.txt")
            #expect(recorded["lib/sub1/f1.txt"]?.movedTo == "vendor/sub1/f1.txt")
            #expect(recorded["vendor"]?.movedFrom == "lib")
            try await fixture.expectHistoryMatchesDisk(folder.id)
        }
    }

    @Test("a renamed and edited file is still a rename, and its new content is what is copied", .safety("M12"))
    func renamedAndEdited() async throws {
        try await StoreFixture.with(files: ["a.txt": "one"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            try move(fixture.path("a.txt"), fixture.path("b.txt"))
            try append(fixture.path("b.txt"), " two")
            let result = try await fixture.store.capture(folder: folder.id, paths: ["a.txt", "b.txt"])
            let moved = try #require(try await fixture.recorded(result)["b.txt"])
            #expect(moved.movedFrom == "a.txt")
            #expect(try String(contentsOfFile: fixture.copyPath(moved), encoding: .utf8) == "one two")
        }
    }

    // MARK: What must not be taken for a rename

    @Test("two identical files: the one renamed is paired by inode, the one deleted is not", .safety("M13"))
    func identicalFiles() async throws {
        try await StoreFixture.with(files: ["a.txt": "same", "b.txt": "same"]) { fixture in
            try setDates(fixture.path("a.txt"), modified: timespec(tv_sec: 1_700_000_000, tv_nsec: 0), created: timespec(tv_sec: 1_600_000_000, tv_nsec: 0))
            try setDates(fixture.path("b.txt"), modified: timespec(tv_sec: 1_700_000_000, tv_nsec: 0), created: timespec(tv_sec: 1_600_000_000, tv_nsec: 0))
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            try move(fixture.path("a.txt"), fixture.path("c.txt"))
            try remove(fixture.path("b.txt"))
            let result = try await fixture.store.capture(folder: folder.id, paths: ["a.txt", "b.txt", "c.txt"])
            let recorded = try await fixture.recorded(result)
            #expect(result.renames == 1)
            #expect(recorded["c.txt"]?.movedFrom == "a.txt" && recorded["a.txt"]?.movedTo == "c.txt")
            #expect(recorded["b.txt"]?.kind == .deleted && recorded["b.txt"]?.movedTo == nil)
        }
    }

    @Test("rename halves captured separately are a deletion, then a plain new file", .safety("M13"))
    func halvesInSeparateCaptures() async throws {
        try await StoreFixture.with(files: ["a.txt": "text"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            try move(fixture.path("a.txt"), fixture.path("b.txt"))
            let first = try await fixture.store.capture(folder: folder.id, paths: ["a.txt"])
            let second = try await fixture.store.capture(folder: folder.id, paths: ["b.txt"])
            #expect(first.renames == 0 && second.renames == 0)
            let gone = try await fixture.recorded(first)["a.txt"]
            let new = try await fixture.recorded(second)["b.txt"]
            #expect(gone?.kind == .deleted && gone?.movedTo == nil && new?.movedFrom == nil)
            try await fixture.expectHistoryMatchesDisk(folder.id)
        }
    }

    @Test("an editor save (temporary file renamed over the original) is a new version, not a rename", .safety("M13"))
    func editorSave() async throws {
        try await StoreFixture.with(files: ["notes.md": "v1"]) { fixture in
            let (folder, baseline) = try await fixture.store.watch(fixture.watched)
            let before = try await fixture.entry(folder.id, baseline, "notes.md")
            try fixture.write("notes.md.tmp", "v2")
            try move(fixture.path("notes.md.tmp"), fixture.path("notes.md"))
            let result = try await fixture.store.capture(folder: folder.id, paths: ["notes.md.tmp", "notes.md"])
            let recorded = try await fixture.recorded(result)
            #expect(result.renames == 0 && recorded.keys.sorted() == ["notes.md"])
            #expect(recorded["notes.md"]?.movedFrom == nil && recorded["notes.md"]?.inode != before.inode)
            #expect(try String(contentsOfFile: fixture.copy(recorded, "notes.md"), encoding: .utf8) == "v2")
            // The old version is still restorable from the baseline's copy.
            #expect(try String(contentsOfFile: fixture.copyPath(before), encoding: .utf8) == "v1")
        }
    }

    @Test("two files swapping names are two new versions, not renames", .safety("M13"))
    func swap() async throws {
        try await StoreFixture.with(files: ["a.txt": "A", "b.txt": "B"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            try move(fixture.path("a.txt"), fixture.path("t"))
            try move(fixture.path("b.txt"), fixture.path("a.txt"))
            try move(fixture.path("t"), fixture.path("b.txt"))
            let result = try await fixture.store.capture(folder: folder.id, paths: ["a.txt", "b.txt"])
            let recorded = try await fixture.recorded(result)
            #expect(result.renames == 0 && recorded["a.txt"]?.movedFrom == nil)
            try await fixture.expectHistoryMatchesDisk(folder.id)
        }
    }

    @Test("a deleted file with two new hard links is not guessed as a rename to either", .safety("M13"))
    func ambiguousHardLinks() async throws {
        try await StoreFixture.with(files: ["a.txt": "data"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            #expect(link(fixture.path("a.txt"), fixture.path("b.txt")) == 0)
            #expect(link(fixture.path("a.txt"), fixture.path("c.txt")) == 0)
            try remove(fixture.path("a.txt"))
            let result = try await fixture.store.capture(folder: folder.id, paths: ["a.txt", "b.txt", "c.txt"])
            let recorded = try await fixture.recorded(result)
            #expect(result.renames == 0 && recorded["a.txt"]?.movedTo == nil)
            #expect(recorded["b.txt"]?.movedFrom == nil && recorded["c.txt"]?.movedFrom == nil)
        }
    }

    @Test("a file renamed to an ignored name is a deletion, not a rename", .safety("M13", "R10"))
    func renamedToIgnored() async throws {
        try await StoreFixture.with(files: ["draft.txt": "x"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            try move(fixture.path("draft.txt"), fixture.path("draft.tmp"))
            let result = try await fixture.store.capture(folder: folder.id, paths: ["draft.txt", "draft.tmp"])
            let recorded = try await fixture.recorded(result)
            #expect(recorded.keys.sorted() == ["draft.txt"] && recorded["draft.txt"]?.movedTo == nil)
        }
    }

    // MARK: Exact names

    @Test("a case-only rename is recorded with the new spelling's exact bytes, even when asked with the old one", .safety("M14"))
    func caseOnlyRename() async throws {
        try await StoreFixture.with(files: ["readme.md": "text"]) { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            try move(fixture.path("readme.md"), fixture.path("README.md"))
            let result = try await fixture.store.capture(folder: folder.id, paths: ["readme.md"])
            let recorded = try await fixture.recorded(result)
            #expect(recorded.keys.map { Array($0.utf8) } == [Array("README.md".utf8)])
            #expect(recorded["README.md"]?.kind == .file && result.deletionsRecorded == 0)
            try await fixture.expectHistoryMatchesDisk(folder.id)
        }
    }

    @Test("a path given in another Unicode form is recorded as the name is on disk", .safety("M14"))
    func unicodeForm() async throws {
        let composed = "caf\u{E9}/men\u{FC}.txt", decomposed = "cafe\u{301}/menu\u{308}.txt"
        try await StoreFixture.with { fixture in
            let (folder, _) = try await fixture.store.watch(fixture.watched)
            try fixture.write(composed, "x")
            // Asked for the folder in decomposed form, as an event might name it.
            let result = try await fixture.store.capture(folder: folder.id, paths: [String(decomposed.split(separator: "/")[0])])
            let recorded = try await fixture.recorded(result)
            #expect(Set(recorded.keys.map { Array($0.utf8) }) == Set([Array("caf\u{E9}".utf8), Array(composed.utf8)]))
            try await fixture.expectHistoryMatchesDisk(folder.id)
        }
    }
}
