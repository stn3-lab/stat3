// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Stat3Harness",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Stat3Harness", targets: ["Stat3Harness"]),
        .executable(name: "stat3-harness", targets: ["Stat3HarnessCLI"]),
    ],
    targets: [
        .target(name: "Stat3Harness"),
        .executableTarget(name: "Stat3HarnessCLI", dependencies: ["Stat3Harness"]),
        .testTarget(name: "Stat3HarnessTests", dependencies: ["Stat3Harness"]),
    ]
)
