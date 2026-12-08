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
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1"),
    ],
    targets: [
        .target(name: "UndoIPC"),
        .target(
            name: "UndoKit",
            dependencies: [
                "UndoIPC",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
        .testTarget(name: "UndoKitTests", dependencies: ["UndoKit", "UndoIPC"]),
        .testTarget(name: "UndoKitIntegrationTests", dependencies: ["UndoKit"]),
    ],
    swiftLanguageModes: [.v6]
)
