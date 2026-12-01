// swift-tools-version:5.9
// Every Swift library Pcode.app uses. The app build copies this package into
// the Ghostty checkout as macos/PCodeDeps, and the pbxproj patch links its one
// product, so a new library is a change here alone: add it below and to
// PCodeDeps.swift, build, then copy the pins Xcode chose back as build.sh's
// note says. Package.resolved beside this file is the whole app workspace's
// (upstream's Sparkle too), not this package's own.
import PackageDescription

let package = Package(
    name: "PCodeDeps",
    platforms: [.macOS("15.0")],
    products: [
        .library(name: "PCodeDeps", targets: ["PCodeDeps"]),
    ],
    dependencies: [
        .package(url: "https://github.com/gonzalezreal/textual", exact: "0.5.0"),
        .package(url: "https://github.com/swiftlang/swift-markdown", exact: "0.9.0"),
        .package(url: "https://github.com/CodeEditApp/CodeEditSourceEditor", exact: "0.15.2"),
        .package(url: "https://github.com/ChimeHQ/LanguageServerProtocol", exact: "0.14.2"),
        .package(url: "https://github.com/ChimeHQ/JSONRPC", exact: "0.9.2"),
    ],
    targets: [
        .target(
            name: "PCodeDeps",
            dependencies: [
                .product(name: "Textual", package: "textual"),
                .product(name: "Markdown", package: "swift-markdown"),
                .product(name: "CodeEditSourceEditor", package: "CodeEditSourceEditor"),
                .product(name: "LanguageServerProtocol", package: "LanguageServerProtocol"),
                .product(name: "JSONRPC", package: "JSONRPC"),
            ]
        ),
    ]
)
