// swift-tools-version: 5.9
// Prints the token stream of Swift files for scripts/ci-comment-only.py.
// swift-syntax is pinned exactly: the classifier's verdict depends on how this
// version lexes, and a change of version is reviewed like any other change.
// 603.x is the line released with Swift 6.3 (Xcode 26.4 and later); a file it
// cannot parse makes the classifier fall back to the full test run.
import PackageDescription

let package = Package(
    name: "swift-token-dump",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-syntax.git", exact: "603.0.2"),
    ],
    targets: [
        .executableTarget(
            name: "swift-token-dump",
            dependencies: [
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftParser", package: "swift-syntax"),
            ]
        ),
    ]
)
