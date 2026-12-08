// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "UndoKit",
    platforms: [.macOS(.v14)],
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
