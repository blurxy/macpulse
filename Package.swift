// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "MacPulse",
    platforms: [.macOS("14.4")],
    targets: [
        .target(name: "MacPulseCore"),
        .target(name: "ProcessProbe"),
        .executableTarget(name: "MacPulse", dependencies: ["MacPulseCore", "ProcessProbe"]),
        .testTarget(name: "MacPulseCoreTests", dependencies: ["MacPulseCore"], resources: [.process("Fixtures")])
    ]
)
