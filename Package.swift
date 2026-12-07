// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacPulse",
    platforms: [.macOS("14.4")],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "0.12.1")
    ],
    targets: [
        .target(name: "MacPulseCore"),
        .target(name: "ProcessProbe"),
        .executableTarget(name: "MacPulse", dependencies: ["MacPulseCore", "ProcessProbe"]),
        .executableTarget(name: "macpulse-mcp", dependencies: ["MacPulseCore", .product(name: "MCP", package: "swift-sdk")]),
        .testTarget(name: "MacPulseCoreTests",
                    dependencies: ["MacPulseCore", "macpulse-mcp", .product(name: "MCP", package: "swift-sdk")],
                    resources: [.process("Fixtures")])
    ],
    swiftLanguageModes: [.v5]
)
