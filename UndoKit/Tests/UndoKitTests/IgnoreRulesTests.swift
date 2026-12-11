import Foundation
import Testing
@testable import UndoKit

@Suite("Ignore rules", .timeLimit(.minutes(5)))
struct IgnoreRulesTests {
    struct Case: Sendable, CustomTestStringConvertible {
        var rules: String
        var path: String
        var isDirectory = false
        var caseSensitive = false
        var ignored: Bool
        var testDescription: String { "\(rules.replacingOccurrences(of: "\n", with: " | ")) vs \(path)" }
    }

    static let cases: [Case] = [
        // Names at any depth.
        Case(rules: "node_modules/", path: "node_modules", isDirectory: true, ignored: true),
        Case(rules: "node_modules/", path: "web/app/node_modules", isDirectory: true, ignored: true),
        Case(rules: "node_modules/", path: "web/node_modules/react/index.js", ignored: true),
        Case(rules: "node_modules/", path: "node_modules", isDirectory: false, ignored: false),
        Case(rules: "node_modules/", path: "my_node_modules", isDirectory: true, ignored: false),
        Case(rules: "*.tmp", path: "a.tmp", ignored: true),
        Case(rules: "*.tmp", path: "deep/er/b.tmp", ignored: true),
        Case(rules: "*.tmp", path: "a.tmp.txt", ignored: false),
        Case(rules: "*.tmp", path: ".tmp", ignored: true),
        Case(rules: ".DS_Store", path: "x/.DS_Store", ignored: true),
        // Anchored rules.
        Case(rules: "build/out", path: "build/out/x.o", ignored: true),
        Case(rules: "build/out", path: "app/build/out", isDirectory: true, ignored: false),
        Case(rules: "/build", path: "build", isDirectory: true, ignored: true),
        Case(rules: "/build", path: "src/build", isDirectory: true, ignored: false),
        Case(rules: "docs/*.pdf", path: "docs/a.pdf", ignored: true),
        Case(rules: "docs/*.pdf", path: "docs/sub/a.pdf", ignored: false),
        // **
        Case(rules: "**/cache", path: "cache", isDirectory: true, ignored: true),
        Case(rules: "**/cache", path: "a/b/cache", isDirectory: true, ignored: true),
        Case(rules: "logs/**", path: "logs", isDirectory: true, ignored: false),
        Case(rules: "logs/**", path: "logs/today.txt", ignored: true),
        Case(rules: "a/**/b", path: "a/b", ignored: true),
        Case(rules: "a/**/b", path: "a/x/y/b", ignored: true),
        Case(rules: "a/**/b", path: "a/x/y/c", ignored: false),
        // ? and sets.
        Case(rules: "file?.txt", path: "file1.txt", ignored: true),
        Case(rules: "file?.txt", path: "file10.txt", ignored: false),
        Case(rules: "[ab].txt", path: "b.txt", ignored: true),
        Case(rules: "[ab].txt", path: "c.txt", ignored: false),
        Case(rules: "v[0-9]", path: "v7", ignored: true),
        Case(rules: "v[!0-9]", path: "v7", ignored: false),
        Case(rules: "v[!0-9]", path: "vx", ignored: true),
        // Escapes, comments, blank lines and trailing spaces.
        Case(rules: "\\#notes", path: "#notes", ignored: true),
        Case(rules: "# comment\n\n*.log   ", path: "a.log", ignored: true),
        Case(rules: "# *.log", path: "a.log", ignored: false),
        Case(rules: "\\!important", path: "!important", ignored: true),
        Case(rules: "lit\\*", path: "lit*", ignored: true),
        Case(rules: "lit\\*", path: "litx", ignored: false),
        // Case follows the volume; normalization never matters.
        Case(rules: "*.TMP", path: "a.tmp", caseSensitive: false, ignored: true),
        Case(rules: "*.TMP", path: "a.tmp", caseSensitive: true, ignored: false),
        Case(rules: "Build/", path: "build", isDirectory: true, caseSensitive: false, ignored: true),
        Case(rules: "Build/", path: "build", isDirectory: true, caseSensitive: true, ignored: false),
        Case(rules: "caf\u{E9}", path: "cafe\u{301}", caseSensitive: true, ignored: true),
        Case(rules: "cafe\u{301}", path: "caf\u{E9}", caseSensitive: false, ignored: true),
        Case(rules: "[\u{C9}]x", path: "\u{E9}x", caseSensitive: false, ignored: true),
    ]

    @Test("rules match the way the volume compares names", arguments: cases)
    func matching(_ example: Case) throws {
        let rules = try IgnoreRules(example.rules, caseSensitive: example.caseSensitive)
        #expect(try rules.isIgnored(example.path, isDirectory: example.isDirectory) == example.ignored)
    }

    @Test("defaults ignore dependency and cache folders but not .git or project output")
    func defaults() throws {
        let rules = try IgnoreRules(IgnoreRules.defaultText, caseSensitive: false)
        for directory in ["node_modules", ".build", "DerivedData", ".venv", "venv", "__pycache__", ".next", ".turbo",
                          ".gradle", ".pytest_cache", ".mypy_cache", ".tox"] {
            #expect(try rules.isIgnored("pkg/" + directory, isDirectory: true), "\(directory)")
        }
        #expect(try rules.isIgnored(".DS_Store", isDirectory: false))
        #expect(try rules.isIgnored("x/y.tmp", isDirectory: false))
        for kept in [".git", "dist", "build", "target", "src"] {
            #expect(try !rules.isIgnored(kept, isDirectory: true), "\(kept)")
        }
        #expect(try !rules.isIgnored(".git/HEAD", isDirectory: false))
    }

    @Test("negation and malformed rules are rejected with the line number")
    func rejected() {
        #expect(throws: IgnoreRules.Problem.negationUnsupported(line: 2, "!keep.tmp")) {
            try IgnoreRules("*.tmp\n!keep.tmp", caseSensitive: false)
        }
        #expect(throws: IgnoreRules.Problem.emptyPattern(line: 1, "/")) { try IgnoreRules("/", caseSensitive: false) }
        #expect(throws: IgnoreRules.Problem.self) { try IgnoreRules("a[bc", caseSensitive: false) }
        #expect(throws: IgnoreRules.Problem.self) { try IgnoreRules("a//b", caseSensitive: false) }
        #expect(throws: IgnoreRules.Problem.self) { try IgnoreRules("**", caseSensitive: false) }
        #expect(throws: IgnoreRules.Problem.self) { try IgnoreRules("trailing\\", caseSensitive: false) }
    }

    @Test("a folder's rules start as the defaults, are validated when changed, and survive in the folder list")
    func storedPerFolder() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentundo-ignore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let list = directory.appendingPathComponent("folders.plist")
        let journal = try await Journal.open(at: directory.appendingPathComponent("history.sqlite"),
                                             clock: SystemWallClock(), foldersList: list)
        let folder = try await journal.addFolder(path: "/tmp/project", caseSensitive: false)
        #expect(folder.ignoreRules == IgnoreRules.defaultText)
        await #expect(throws: IgnoreRules.Problem.self) {
            try await journal.setIgnoreRules("!nope", folder: folder.id)
        }
        try await journal.setIgnoreRules("*.log\n", folder: folder.id)
        #expect(try await journal.folder(folder.id)?.ignoreRules == "*.log\n")
        #expect(try FolderList.read(from: list).map(\.ignoreRules) == ["*.log\n"])
        try await journal.close()
    }
}
