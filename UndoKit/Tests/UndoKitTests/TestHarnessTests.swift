import Darwin
import Foundation
import Testing
import UndoTestSupport

@Suite("Seeded generator", .timeLimit(.minutes(5)))
struct SeededGeneratorTests {
    @Test("matches the SplitMix64 reference outputs, so a printed seed replays the same run anywhere")
    func referenceOutputs() {
        var zero = SeededGenerator(seed: 0)
        #expect(zero.next() == 0xE220_A839_7B1D_CDAF)
        var generator = SeededGenerator(seed: 1_234_567)
        #expect((0..<5).map { _ in generator.next() } == [6_457_827_717_110_365_317, 3_203_168_211_198_807_973,
                                                          9_817_491_932_198_370_423, 4_593_380_528_125_082_431,
                                                          16_408_922_859_458_223_821])
    }

    @Test("bounded draws stay in range, reach every value, and repeat for the same seed")
    func boundedDraws() {
        var first = SeededGenerator(seed: 42), second = SeededGenerator(seed: 42)
        var seen = Set<Int>()
        for _ in 0..<2_000 {
            let value = first.below(7)
            #expect(value == second.below(7))
            #expect((0..<7).contains(value))
            seen.insert(value)
        }
        #expect(seen.count == 7)
        #expect((0..<100).allSatisfy { _ in (3...5).contains(first.int(in: 3...5)) })
        var items = Array(0..<50)
        first.shuffle(&items)
        #expect(items.sorted() == Array(0..<50) && items != Array(0..<50))
        #expect(first.bytes(13).count == 13)
    }

    @Test("a seed comes from the environment when set; a value that is not a number throws")
    func seedFromEnvironment() throws {
        #expect(try SeededGenerator.seed(fromEnvironment: "UNDO_TEST_SEED_NOT_SET_ANYWHERE", fallback: 7) == 7)
        setenv("UNDO_TEST_SEED_PROBE", "0x1F", 1)
        defer { unsetenv("UNDO_TEST_SEED_PROBE") }
        #expect(try SeededGenerator.seed(fromEnvironment: "UNDO_TEST_SEED_PROBE", fallback: 7) == 31)
        setenv("UNDO_TEST_SEED_PROBE", "12x", 1)
        #expect(throws: SeededGenerator.BadSeed.self) { try SeededGenerator.seed(fromEnvironment: "UNDO_TEST_SEED_PROBE", fallback: 7) }
    }
}

@Suite("Tree digest", .timeLimit(.minutes(5)))
struct TreeDigestTests {
    @Test("a digest sees contents, mode, flags, dates, xattrs, link targets and exact names; folder dates only when asked")
    func seesEveryChange() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agentundo-digest-\(UUID().uuidString)").path
        #expect(mkdir(root, 0o755) == 0 && mkdir(root + "/dir", 0o755) == 0)
        defer { try? FileManager.default.removeItem(atPath: root) }
        func write(_ name: String, _ text: String) {
            let descriptor = open(root + "/" + name, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            _ = text.withCString { Darwin.write(descriptor, $0, strlen($0)) }
            close(descriptor)
        }
        let composed = "caf\u{E9}.txt", decomposed = "cafe\u{301}.txt"
        write("dir/a.txt", "one")
        write(composed, "accent")
        #expect(symlink("dir/a.txt", root + "/link") == 0)
        let base = try TreeDigest.of(root)
        #expect(Set(base.items.keys) == ["dir", "dir/a.txt", "caf%C3%A9.txt", "link"])
        #expect(base[composed] != nil && base[decomposed] == nil)
        #expect(TreeDigest.key(decomposed) == "cafe%CC%81.txt" && TreeDigest.key("100%") == "100%25")
        #expect(try TreeDigest.of(root) == base)

        func changed(_ change: () -> Void) throws -> [String] {
            let before = try TreeDigest.of(root)
            change()
            return try TreeDigest.of(root).differences(from: before)
        }
        #expect(try changed { write("dir/a.txt", "two") }.first?.hasPrefix("~ dir/a.txt") == true)
        #expect(try changed { chmod(root + "/dir/a.txt", 0o600) }.count == 1)
        #expect(try changed { chflags(root + "/dir/a.txt", UInt32(UF_HIDDEN)) }.count == 1)
        #expect(try changed { setxattr(root + "/dir/a.txt", "com.example.t", "v", 1, 0, XATTR_NOFOLLOW) }.count == 1)
        #expect(try changed {
            var times = [timespec(tv_sec: 1_000, tv_nsec: 5), timespec(tv_sec: 1_000, tv_nsec: 5)]
            utimensat(AT_FDCWD, root + "/dir/a.txt", &times, AT_SYMLINK_NOFOLLOW)
        }.count == 1)
        #expect(try changed { unlink(root + "/link"); symlink("elsewhere", root + "/link") } == [
            "~ link: expected symlink 0 -> dir/a.txt, found symlink 0 -> elsewhere"])
        #expect(try changed { rename(root + "/" + composed, root + "/" + decomposed) }.count == 2)
        // Adding a file changes its folder's dates, which count only with folderDates.
        let withDates = try TreeDigest.of(root, options: TreeDigest.Options(folderDates: true))
        write("dir/b.txt", "new")
        #expect(try TreeDigest.of(root).differences(from: base).contains { $0.hasPrefix("+ dir/b.txt") })
        #expect(try TreeDigest.of(root, options: TreeDigest.Options(folderDates: true)).differences(from: withDates)
            .contains { $0.hasPrefix("~ dir:") })
        let excluded = try TreeDigest.of(root, options: TreeDigest.Options(exclude: { $0.hasPrefix("dir") }))
        #expect(excluded.items.keys.allSatisfy { !$0.hasPrefix("dir") })
    }
}
