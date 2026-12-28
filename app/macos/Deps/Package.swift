// swift-tools-version:5.9
// Every Swift library Pcode.app uses. Pcode.xcodeproj links this package's one
// product, so a new library is a change here alone: add it below and to
// Deps.swift, build with PCODE_UPDATE_PACKAGES=1, then commit the Package.resolved Xcode updates in
// Pcode.xcodeproj/project.xcworkspace/xcshareddata/swiftpm.
import PackageDescription

let package = Package(
    name: "Deps",
    platforms: [.macOS("15.0")],
    products: [
        .library(name: "Deps", targets: ["Deps"]),
    ],
    dependencies: [
        .package(url: "https://github.com/gonzalezreal/textual", exact: "0.5.0"),
        .package(url: "https://github.com/swiftlang/swift-markdown", exact: "0.9.0"),
        .package(url: "https://github.com/CodeEditApp/CodeEditSourceEditor", exact: "0.15.2"),
        .package(url: "https://github.com/ChimeHQ/LanguageServerProtocol", exact: "0.14.2"),
        .package(url: "https://github.com/ChimeHQ/JSONRPC", exact: "0.9.2"),
        // Our fork, for two changes not yet upstream (see its CHANGELOG): dev/dependencies.md.
        .package(url: "https://github.com/aweis89/MermaidKit", revision: "2852472e4d8364473ec49c7951f49d6bb62aabe1"),
    ],
    targets: [
        .target(
            name: "Deps",
            dependencies: [
                .product(name: "Textual", package: "textual"),
                .product(name: "Markdown", package: "swift-markdown"),
                .product(name: "CodeEditSourceEditor", package: "CodeEditSourceEditor"),
                .product(name: "LanguageServerProtocol", package: "LanguageServerProtocol"),
                .product(name: "JSONRPC", package: "JSONRPC"),
                .product(name: "MermaidLayout", package: "MermaidKit"),
            ]
        ),
    ]
)
