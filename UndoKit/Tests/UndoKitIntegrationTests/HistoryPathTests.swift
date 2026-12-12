import CryptoKit
import Darwin
import Foundation
import Testing
@testable import UndoKit
import UndoTestSupport

/// Name pairs and whether APFS treats them as the same name (case-insensitive, case-sensitive).
/// Same table as the unit tests' `apfsNamePairs`, checked here against real volumes.
private let namePairs: [(a: String, b: String, sameInsensitive: Bool, sameSensitive: Bool)] = [
    ("Foo", "foo", true, false),
    ("caf\u{E9}", "cafe\u{301}", true, true),
    ("CAF\u{C9}", "cafe\u{301}", true, false),
    ("Stra\u{DF}e", "STRASSE", true, false),
    ("Stra\u{DF}e", "stra\u{1E9E}e", true, false),
    ("I", "\u{131}", false, false),
    ("\u{130}", "i", false, false),
    ("\u{3A3}", "\u{3C2}", true, false),
    ("\u{3A3}", "\u{3C3}", true, false),
    ("\u{FB01}", "fi", true, false),
    ("\u{212B}", "\u{C5}", true, true),
    ("K", "\u{212A}", true, true),
    ("\u{1F600}a", "\u{1F600}A", true, false),
    ("\u{AC00}", "\u{1100}\u{1161}", true, true),
    ("a.txt", "a.TXT", true, false),
    ("a", "b", false, false),
]

private func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

/// Creates a file with exactly these name bytes: Darwin calls take the String's UTF-8 as is, where
/// FileManager would convert the name to decomposed form first.
private func createFile(_ path: String, contents: [UInt8] = []) throws {
    let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
    guard fd >= 0 else { throw posixError() }
    defer { close(fd) }
    guard contents.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == contents.count else { throw posixError() }
}

/// Names in a directory, exactly as stored (raw readdir, no Foundation conversion).
private func rawNames(in directory: String) throws -> [String] {
    guard let dir = opendir(directory) else { throw posixError() }
    defer { closedir(dir) }
    var names: [String] = []
    while let entry = readdir(dir) {
        let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
            String(decoding: bytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
        }
        if name != ".", name != ".." { names.append(name) }
    }
    return names
}

private func exists(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
}

private func sha256(_ path: String) throws -> String {
    let fd = open(path, O_RDONLY)
    guard fd >= 0 else { throw posixError() }
    defer { close(fd) }
    var hasher = SHA256()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
        let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard count >= 0 else { throw posixError() }
        if count == 0 { break }
        hasher.update(data: buffer[0..<count])
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

private func checkKeysAgreeWithAPFS(caseSensitive: Bool) throws {
    let volume = try TemporaryAPFSVolume.requireCurrent()
    #expect(try PathKey.volumeIsCaseSensitive(atPath: volume.root.path) == caseSensitive)
    for pair in namePairs {
        let dir = try volume.makeScratchDirectory().path
        try createFile(dir + "/" + pair.a)
        // APFS keeps the name exactly as given.
        #expect(try rawNames(in: dir).map { Array($0.utf8) } == [Array(pair.a.utf8)])
        let apfsSame = exists(dir + "/" + pair.b)
        let keySame = try PathKey.key(for: pair.a, caseSensitive: caseSensitive)
            == PathKey.key(for: pair.b, caseSensitive: caseSensitive)
        #expect(apfsSame == keySame, "\(pair.a.unicodeScalars.map(\.value)) vs \(pair.b.unicodeScalars.map(\.value))")
        #expect(apfsSame == (caseSensitive ? pair.sameSensitive : pair.sameInsensitive), "table out of date")
    }
}

@Suite("Path keys agree with case-insensitive APFS", .temporaryAPFSVolume, .timeLimit(.minutes(5)))
struct PathKeyCaseInsensitiveAPFSTests {
    @Test("two names get the same key exactly when the volume treats them as one", .safety("M33"))
    func keysAgree() throws { try checkKeysAgreeWithAPFS(caseSensitive: false) }
}

@Suite("Path keys agree with case-sensitive APFS", .temporaryAPFSVolume(caseSensitive: true), .timeLimit(.minutes(5)))
struct PathKeyCaseSensitiveAPFSTests {
    @Test("two names get the same key exactly when the volume treats them as one", .safety("M33"))
    func keysAgree() throws { try checkKeysAgreeWithAPFS(caseSensitive: true) }
}

@Suite("History with real copies", .temporaryAPFSVolume, .timeLimit(.minutes(5)))
struct HistoryCopyTests {
    @Test("a name's exact form survives history, the store and a restore", .safety("M33", "M42"))
    func exactNameSurvives() async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try volume.makeScratchDirectory(named: "watched").path
        let store = locations.storeRoot.path
        let restored = try volume.makeScratchDirectory(named: "restored").path
        try FileManager.default.createDirectory(atPath: store, withIntermediateDirectories: true)
        let composed = "R\u{E9}sum\u{E9}.txt"
        try createFile(watched + "/" + composed, contents: Array("hello".utf8))

        let journal = try await Journal.open(at: locations.databaseURL, clock: TestWallClock())
        let folder = try await journal.addFolder(path: watched, caseSensitive: false)
        let name = try #require(try rawNames(in: watched).first)
        #expect(clonefile(watched + "/" + name, store + "/copy-1", 0) == 0)
        let snapshot = try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .baseline, entries: [
            EntryDraft(relativePath: name, kind: .file, storedPath: "copy-1"),
        ]))

        let entry = try #require(try await journal.entry("re\u{301}sume\u{301}.TXT", folder: folder.id, at: snapshot.id))
        #expect(clonefile(store + "/" + (entry.storedPath ?? ""), restored + "/" + entry.relativePath, 0) == 0)
        #expect(try rawNames(in: restored).map { Array($0.utf8) } == [Array(composed.utf8)])
        #expect(try sha256(restored + "/" + composed) == sha256(watched + "/" + composed))
    }

    @Test("a renamed folder's shared copies survive cleanup and restore identically", .safety("M32", "R2"),
          arguments: [(LicenseTier.pro, 31.0), (.free, 8.0)])
    func renamedFolderSurvivesCleanup(tier: LicenseTier, daysLater: Double) async throws {
        let volume = try TemporaryAPFSVolume.requireCurrent()
        let locations = try volume.makeEngineLocations()
        let watched = try volume.makeScratchDirectory(named: "watched").path
        let store = locations.storeRoot.path
        let clock = TestWallClock()
        let journal = try await Journal.open(at: locations.databaseURL, clock: clock)
        let folder = try await journal.addFolder(path: watched, caseSensitive: false)

        // Clones a watched file into store/<folder>/<snapshot>/<path> and returns the stored path.
        func copy(_ relativePath: String, snapshot: String) throws -> String {
            let stored = "\(folder.uuid)/\(snapshot)/\(relativePath)"
            let parent = (store + "/" + stored as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            guard clonefile(watched + "/" + relativePath, store + "/" + stored, 0) == 0 else { throw posixError() }
            return stored
        }

        // Day 0: baseline of src/ with three files.
        try FileManager.default.createDirectory(atPath: watched + "/src", withIntermediateDirectories: false)
        var original: [String: String] = [:]
        for name in ["a.txt", "b.txt", "c.txt"] {
            try createFile(watched + "/src/" + name, contents: (0..<4096).map { _ in UInt8.random(in: 0...255) })
            original[name] = try sha256(watched + "/src/" + name)
        }
        let s1 = UUID().uuidString
        try await journal.record(SnapshotDraft(uuid: s1, folderID: folder.id, trigger: .baseline, entries: [
            EntryDraft(relativePath: "src", kind: .dir),
            EntryDraft(relativePath: "src/a.txt", kind: .file, storedPath: try copy("src/a.txt", snapshot: s1)),
            EntryDraft(relativePath: "src/b.txt", kind: .file, storedPath: try copy("src/b.txt", snapshot: s1)),
            EntryDraft(relativePath: "src/c.txt", kind: .file, storedPath: try copy("src/c.txt", snapshot: s1)),
        ]))

        // Day 1: c.txt is edited (its old copy becomes history).
        clock.advance(by: 86_400)
        unlink(watched + "/src/c.txt")
        try createFile(watched + "/src/c.txt", contents: Array("edited".utf8))
        let s2 = UUID().uuidString
        try await journal.record(SnapshotDraft(uuid: s2, folderID: folder.id, trigger: .change, entries: [
            EntryDraft(relativePath: "src/c.txt", kind: .file, storedPath: try copy("src/c.txt", snapshot: s2)),
        ]))

        // Day 2: src/ is renamed to lib/; the new entries reuse the existing copies.
        clock.advance(by: 86_400)
        guard rename(watched + "/src", watched + "/lib") == 0 else { throw posixError() }
        let current = try #require(try await journal.snapshot(at: clock.now(), folder: folder.id))
        var renameEntries = [EntryDraft(relativePath: "src", kind: .deleted, movedTo: "lib"),
                             EntryDraft(relativePath: "lib", kind: .dir, movedFrom: "src")]
        for entry in try await journal.tree(folder: folder.id, at: current.id, under: "src") {
            let newPath = "lib" + entry.relativePath.dropFirst("src".count)
            renameEntries.append(EntryDraft(relativePath: entry.relativePath, kind: .deleted, movedTo: newPath))
            renameEntries.append(EntryDraft(relativePath: newPath, kind: .file, movedFrom: entry.relativePath,
                                            storedPath: entry.storedPath))
        }
        try await journal.record(SnapshotDraft(folderID: folder.id, trigger: .change, entries: renameEntries))

        // Past the retention window: cleanup may delete only the replaced version of c.txt.
        clock.advance(by: daysLater * 86_400)
        let result = try await journal.prune(tier: tier)
        #expect(result.deletableStoredPaths == ["\(folder.uuid)/\(s1)/src/c.txt"])
        for path in result.deletableStoredPaths {
            guard unlink(store + "/" + path) == 0 else { throw posixError() }
        }
        try await journal.finishDeletions(result.deletableStoredPaths)

        // Restore lib/ as it is now, from the store, into a fresh folder: identical files.
        let restoreRoot = try volume.makeScratchDirectory(named: "restore").path
        let latest = try #require(try await journal.snapshot(at: clock.now(), folder: folder.id))
        let tree = try await journal.tree(folder: folder.id, at: latest.id, under: "lib")
        #expect(tree.map(\.relativePath) == ["lib/a.txt", "lib/b.txt", "lib/c.txt"])
        try FileManager.default.createDirectory(atPath: restoreRoot + "/lib", withIntermediateDirectories: false)
        for entry in tree {
            let stored = try #require(entry.storedPath)
            #expect(clonefile(store + "/" + stored, restoreRoot + "/" + entry.relativePath, 0) == 0, "\(stored)")
            #expect(try sha256(restoreRoot + "/" + entry.relativePath) == sha256(watched + "/" + entry.relativePath))
        }
        #expect(try sha256(restoreRoot + "/lib/a.txt") == original["a.txt"])
        #expect(try sha256(restoreRoot + "/lib/b.txt") == original["b.txt"])
        #expect(await journal.restorableSince(tier: tier) > clock.now().addingTimeInterval(-daysLater * 86_400))
    }
}
