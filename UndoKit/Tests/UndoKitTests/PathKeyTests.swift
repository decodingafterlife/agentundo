import Foundation
import Testing
@testable import UndoKit

/// Name pairs and whether APFS treats them as the same name (case-insensitive, case-sensitive).
/// The integration test `PathKeyAPFSAgreementTests` checks the same table against real volumes.
let apfsNamePairs: [(a: String, b: String, sameInsensitive: Bool, sameSensitive: Bool)] = [
    ("Foo", "foo", true, false),
    ("caf\u{E9}", "cafe\u{301}", true, true),             // composed vs decomposed é
    ("CAF\u{C9}", "cafe\u{301}", true, false),
    ("Stra\u{DF}e", "STRASSE", true, false),              // ß folds to ss
    ("Stra\u{DF}e", "stra\u{1E9E}e", true, false),        // ß vs capital ẞ
    ("I", "\u{131}", false, false),                       // dotless ı is not i
    ("\u{130}", "i", false, false),                       // İ is not i
    ("\u{3A3}", "\u{3C2}", true, false),                  // Σ vs final ς
    ("\u{3A3}", "\u{3C3}", true, false),                  // Σ vs σ
    ("\u{FB01}", "fi", true, false),                      // ligature ﬁ
    ("\u{212B}", "\u{C5}", true, true),                   // Ångström sign vs Å (canonical)
    ("K", "\u{212A}", true, true),                        // Kelvin sign vs K (canonical)
    ("\u{1F600}a", "\u{1F600}A", true, false),
    ("\u{AC00}", "\u{1100}\u{1161}", true, true),         // Hangul syllable vs jamo
    ("a.txt", "a.TXT", true, false),
    ("a", "b", false, false),
]

@Suite("Path keys", .timeLimit(.minutes(5)))
struct PathKeyTests {
    @Test("keys match how APFS compares names", arguments: [false, true])
    func keysMatchAPFS(caseSensitive: Bool) throws {
        for pair in apfsNamePairs {
            let same = try PathKey.key(for: pair.a, caseSensitive: caseSensitive)
                == PathKey.key(for: pair.b, caseSensitive: caseSensitive)
            #expect(same == (caseSensitive ? pair.sameSensitive : pair.sameInsensitive),
                    "\(pair.a.unicodeScalars.map(\.value)) vs \(pair.b.unicodeScalars.map(\.value))")
        }
    }

    @Test("each component is keyed separately")
    func componentsKeyedSeparately() throws {
        #expect(try PathKey.key(for: "Src/CAF\u{C9}/Main.swift", caseSensitive: false)
                    == PathKey.key(for: "src/cafe\u{301}/main.swift", caseSensitive: false))
        #expect(try PathKey.key(for: "a/b", caseSensitive: false) != PathKey.key(for: "a/b/c", caseSensitive: false))
    }

    @Test("paths that could escape the folder or name an item two ways are rejected",
          arguments: ["", "/a", "a//b", "a/", "./a", "a/./b", "../a", "a/../b", "..", ".", "a\u{0}b"])
    func invalidPathsRejected(path: String) {
        #expect(throws: PathKey.Problem.self) { try PathKey.key(for: path, caseSensitive: false) }
    }

    @Test("names that only look special are fine", arguments: ["...", ".a", "a..b", "a b", "~", "-"])
    func unusualNamesAccepted(path: String) throws {
        _ = try PathKey.key(for: path, caseSensitive: false)
    }

    @Test("a directory's descendant range holds its descendants and none of its siblings")
    func descendantRange() throws {
        let range = PathKey.descendantRange(ofDirectoryKey: try PathKey.key(for: "src", caseSensitive: false))
        func inside(_ path: String) throws -> Bool {
            let key = try PathKey.key(for: path, caseSensitive: false)
            // SQLite compares TEXT byte by byte; Swift's String < normalizes first, so compare bytes.
            return !bytesLess(key, range.lower) && bytesLess(key, range.upper)
        }
        for path in ["src/a", "src/b/c", "SRC/x", "src/\u{1F600}", "src/\u{10FFFD}"] { #expect(try inside(path), "\(path)") }
        for path in ["src", "src0", "src.txt", "src-x", "srcz", "sr", "a/src/b", "src0/a"] { #expect(try !inside(path), "\(path)") }
    }
}

func bytesLess(_ a: String, _ b: String) -> Bool {
    Array(a.utf8).lexicographicallyPrecedes(Array(b.utf8))
}
