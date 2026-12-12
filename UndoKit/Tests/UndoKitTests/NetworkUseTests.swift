import Foundation
import Testing
import UndoTestSupport

/// No file names, paths, contents or commands may leave the Mac: the engine, agent, CLI and app make
/// no network calls at all until the update check and license activation exist, and those will be
/// the only files allowed to.
@Suite("Network use", .timeLimit(.minutes(5)))
struct NetworkUseTests {
    /// Files allowed to use the network, relative to the repository root. Empty until the update
    /// check (Sparkle) and license activation are added; each entry must be one of those.
    static let allowed: Set<String> = []

    /// APIs that open connections, resolve hosts or hand a URL to something that will fetch it.
    static let forbidden = [
        "URLSession", "URLRequest", "NSURLConnection", "import Network", "NWConnection", "NWListener",
        "NWBrowser", "CFSocket", "CFStreamCreatePairWithSocket", "CFHTTPMessage", "getaddrinfo",
        "gethostbyname", "socket(", "connect(", "sendto(", "WKWebView", "NSWorkspace.shared.open",
        "Data(contentsOf: URL(string",
    ]

    @Test("Rule 7: no shipped source uses the network", .safety("R7"))
    func rule7_noNetworkUse() throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        var scanned = 0
        var problems: [String] = []
        for folder in ["UndoKit/Sources", "App", "Agent", "CLI"] {
            let root = repository.appendingPathComponent(folder)
            guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
                problems.append("\(folder): cannot be listed")
                continue
            }
            for case let file as URL in files where file.pathExtension == "swift" {
                let relative = String(file.path.dropFirst(repository.path.count + 1))
                // Test support is linked only into tests (a CI check keeps it out of the bundle).
                if relative.hasPrefix("UndoKit/Sources/UndoTestSupport/") || Self.allowed.contains(relative) { continue }
                scanned += 1
                let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
                for (index, line) in lines.enumerated() {
                    let code = line.trimmingCharacters(in: .whitespaces)
                    if code.hasPrefix("//") { continue }
                    for api in Self.forbidden where line.contains(api) {
                        problems.append("\(relative):\(index + 1): \(api)")
                    }
                }
            }
        }
        #expect(scanned > 50, "scanned only \(scanned) files")
        #expect(problems.isEmpty, "\(problems.joined(separator: "\n"))")
    }
}
