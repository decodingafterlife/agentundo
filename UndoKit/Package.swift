// swift-tools-version: 6.2
// Lowest Swift shipped by the CI toolchains: Xcode 26.3 (Swift 6.2), 26.6 (6.3), 27.2 (6.4).
import PackageDescription

let package = Package(
    name: "UndoKit",
    platforms: [.macOS(.v15)],
    products: [
        // Engine: runs only inside AgentUndoAgent.
        .library(name: "UndoKit", targets: ["UndoKit"]),
        // XPC protocol and client: linked by the app and the CLI. Must not depend on GRDB.
        .library(name: "UndoIPC", targets: ["UndoIPC"]),
        // The agentundo command: argument, time and path parsing, output, and every command over
        // XPC. Depends only on UndoIPC, so the CLI (also the Claude Code hook) stays small.
        .library(name: "UndoCLI", targets: ["UndoCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1"),
    ],
    targets: [
        .target(name: "UndoIPC"),
        .target(name: "UndoCLI", dependencies: ["UndoIPC"]),
        .target(
            name: "UndoKit",
            dependencies: [
                "UndoIPC",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        // Test-only helpers (temporary APFS volumes, test clock). Not a product: only the test
        // targets link it.
        .target(name: "UndoTestSupport", dependencies: ["UndoKit"]),
        // Test-only executable: takes a snapshot and stops at a chosen point so a test can kill it
        // with SIGKILL. Not a product: the app's targets never link or embed it (CI checks the bundle).
        .executableTarget(name: "UndoKillTestHelper",
                          dependencies: ["UndoKit", .product(name: "GRDB", package: "GRDB.swift")],
                          path: "Tests/UndoKillTestHelper"),
        // Test-only executable: runs the hook exactly as `agentundo hook claude-code` does
        // (`HookMain`), so tests can run many hook processes at once. Links only UndoIPC, like the hook.
        .executableTarget(name: "UndoHookTestHelper", dependencies: ["UndoIPC"], path: "Tests/UndoHookTestHelper"),
        .testTarget(name: "UndoKitTests", dependencies: ["UndoKit", "UndoIPC", "UndoCLI", "UndoTestSupport"]),
        .testTarget(name: "UndoKitIntegrationTests",
                    dependencies: ["UndoKit", "UndoCLI", "UndoTestSupport", "UndoKillTestHelper", "UndoHookTestHelper"]),
    ],
    swiftLanguageModes: [.v6]
)
