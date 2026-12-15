import Foundation
import Testing

/// A hung test must fail with its name in the log within minutes, not hold the run until CI cancels
/// it with nothing to show. `swift test` has no option for a default limit, so every suite carries
/// `.timeLimit(.minutes(5))`, and every test is inside a suite. This checks the test sources.
@Suite("Test time limits", .timeLimit(.minutes(5)))
struct TestTimeLimitTests {
    @Test("every test suite has a 5-minute time limit and no test is outside a suite")
    func everySuiteIsLimited() async throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        // Reading the sources runs off the cooperative pool (see `offPool`).
        let (suites, problems) = try await offPool { try Self.scan(tests) }
        #expect(suites > 40, "found only \(suites) suites under \(tests.path)")
        #expect(problems.isEmpty, "\(problems)")
    }

    private struct NoEnumerator: Error {}

    private static func scan(_ tests: URL) throws -> (Int, [String]) {
        guard let enumerator = FileManager.default.enumerator(at: tests, includingPropertiesForKeys: nil) else {
            throw NoEnumerator()
        }
        let files = enumerator.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        var suites = 0
        var problems: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
            for (index, line) in lines.enumerated() {
                let place = "\(file.lastPathComponent):\(index + 1)"
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("@Suite") {
                    suites += 1
                    if !trimmed.contains(".timeLimit(.minutes(5))") { problems.append("\(place): suite without the time limit") }
                }
                if line.hasPrefix("@Test") { problems.append("\(place): test outside a suite") }
            }
        }
        return (suites, problems)
    }
}
