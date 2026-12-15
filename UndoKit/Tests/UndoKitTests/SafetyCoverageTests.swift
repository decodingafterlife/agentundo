import Foundation
import Testing

/// Every safety rule and test-matrix row in `docs/safety.md` must name at least one test that covers
/// it (the `safety(...)` trait from `UndoTestSupport`), or carry a deferred marker naming the
/// feature it waits for. The release workflow sets `UNDO_SAFETY_RELEASE=1`, which turns every
/// remaining deferred marker into a failure.
@Suite("Safety coverage", .timeLimit(.minutes(5)))
struct SafetyCoverageTests {
    static let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    static let document = packageRoot.deletingLastPathComponent().appendingPathComponent("docs/safety.md")

    struct Document {
        var ids: [String] = []
        var deferred: [String: String] = [:]
        var problems: [String] = []
    }

    struct Citation {
        var id: String
        var test: String
        var place: String
    }

    static func readDocument() throws -> Document {
        var result = Document()
        var inDeferred = false
        let lines = try String(contentsOf: document, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            let text = String(line)
            if text.hasPrefix("## ") { inDeferred = text == "## Deferred coverage" }
            if inDeferred, let match = text.firstMatch(of: /^- (R[0-9]+|M[0-9]{2}): (.+)$/) {
                let id = String(match.1)
                if result.deferred[id] != nil { result.problems.append("line \(index + 1): \(id) is deferred twice") }
                result.deferred[id] = String(match.2)
                continue
            }
            let id: String
            if let rule = text.firstMatch(of: /^- \*\*(R[0-9]+)\.\*\*/) {
                id = String(rule.1)
            } else if let row = text.firstMatch(of: /^\| (M[0-9]{2}) \|/) {
                id = String(row.1)
            } else {
                continue
            }
            if result.ids.contains(id) { result.problems.append("line \(index + 1): \(id) appears twice") }
            result.ids.append(id)
        }
        return result
    }

    /// Every `safety(...)` trait in the test sources, with the test or suite it belongs to.
    static func readCitations() throws -> [Citation] {
        let tests = packageRoot.appendingPathComponent("Tests")
        guard let enumerator = FileManager.default.enumerator(at: tests, includingPropertiesForKeys: nil) else {
            throw CocoaError(.fileReadUnknown)
        }
        let files = enumerator
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        let trait = "." + "safety("  // split so this file is not read as citing anything
        var citations: [Citation] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            var searchStart = text.startIndex
            while let found = text.range(of: trait, range: searchStart..<text.endIndex) {
                searchStart = found.upperBound
                guard let close = text.range(of: ")", range: found.upperBound..<text.endIndex) else { break }
                let arguments = text[found.upperBound..<close.lowerBound]
                let before = text[text.startIndex..<found.lowerBound]
                let line = before.count(where: { $0 == "\n" }) + 1
                let owner = before.ranges(of: /@(Test|Suite)\(\s*"((?:[^"\\]|\\.)*)"/).last
                    .flatMap { before[$0].firstMatch(of: /"((?:[^"\\]|\\.)*)"/).map { String($0.1) } } ?? "(no test)"
                for id in arguments.matches(of: /"([^"]*)"/) {
                    citations.append(Citation(id: String(id.1), test: owner, place: "\(file.lastPathComponent):\(line)"))
                }
            }
        }
        return citations
    }

    @Test("every safety rule and test-matrix row names a test that covers it, or a deferred feature")
    func everyRuleAndRowIsCovered() async throws {
        let (document, citations) = try await offPool { (try Self.readDocument(), try Self.readCitations()) }
        let release = ProcessInfo.processInfo.environment["UNDO_SAFETY_RELEASE"] == "1"
        var problems = document.problems
        #expect(document.ids.filter { $0.hasPrefix("R") }.count >= 10, "rules found: \(document.ids)")
        #expect(document.ids.filter { $0.hasPrefix("M") }.count >= 78, "rows found: \(document.ids)")

        let known = Set(document.ids)
        for citation in citations where !known.contains(citation.id) {
            problems.append("\(citation.place): \"\(citation.test)\" cites \(citation.id), which docs/safety.md does not have")
        }
        for id in document.deferred.keys.sorted() where !known.contains(id) {
            problems.append("deferred marker for \(id), which docs/safety.md does not have")
        }
        let covering = Dictionary(grouping: citations, by: \.id)
        for id in document.ids where covering[id] == nil && document.deferred[id] == nil {
            problems.append("\(id) has no test and no deferred marker")
        }
        for (id, feature) in document.deferred.sorted(by: { $0.key < $1.key }) {
            let count = covering[id]?.count ?? 0
            print("safety coverage: \(id) deferred until \(feature) (\(count) test\(count == 1 ? "" : "s") so far)")
            if release { problems.append("\(id) is still deferred (\(feature)); a release needs its test") }
        }
        print("safety coverage: \(document.ids.count) rules and rows, \(Set(citations.map(\.test)).count) tests, \(document.deferred.count) deferred")

        if !problems.isEmpty {
            let map = document.ids.map { id in
                "\(id): " + (covering[id]?.map { "\($0.test) (\($0.place))" }.joined(separator: "; ") ?? "none")
            }
            Issue.record("\(problems.joined(separator: "\n"))\n\nmap:\n\(map.joined(separator: "\n"))")
        }
    }
}
