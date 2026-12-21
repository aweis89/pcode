// swift-tools-version:5.9
// Every Swift library Pcode.app uses. Pcode.xcodeproj links this package's one
// product, so a new library is a change here alone: add it below and to
// PCodeDeps.swift, build with PCODE_UPDATE_PACKAGES=1, then commit the Package.resolved Xcode updates in
// Pcode.xcodeproj/project.xcworkspace/xcshareddata/swiftpm.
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
