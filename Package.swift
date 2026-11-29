// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "PixelTerminal",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/Lakr233/libghostty-spm.git", from: "2.2.2026112401"),
    ],
    targets: [
        // Pure logic: agent-agnostic session model + Claude Code adapter. No AppKit.
        .target(name: "PixelCore", swiftSettings: [.swiftLanguageMode(.v5)]),
        // Tiny hook helper invoked by Claude Code hooks. Plain C for ~ms startup.
        .executableTarget(name: "pixel-hook"),
        .executableTarget(
            name: "PixelTerminal",
            dependencies: [
                "PixelCore",
                .product(name: "GhosttyTerminal", package: "libghostty-spm"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "PixelCoreTests", dependencies: ["PixelCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
