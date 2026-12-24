// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Stat3",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Stat3Model", targets: ["Stat3Model"]),
        .library(name: "Stat3Store", targets: ["Stat3Store"]),
        .library(name: "Stat3Sources", targets: ["Stat3Sources"]),
        .library(name: "Stat3Charts", targets: ["Stat3Charts"]),
        .library(name: "Stat3UI", targets: ["Stat3UI"]),
        .executable(name: "Stat3", targets: ["Stat3App"]),
        .executable(name: "stat3-probe", targets: ["Stat3Probe"]),
    ],
    targets: [
        .target(
            name: "Stat3Model",
            resources: [.copy("Resources/local-ai-agent.json")]
        ),
        .target(name: "Stat3Store", dependencies: ["Stat3Model"]),
        .target(name: "Stat3Sources", dependencies: ["Stat3Model"]),
        .target(name: "Stat3Charts", dependencies: ["Stat3Model"]),
        .target(
            name: "Stat3UI",
            dependencies: ["Stat3Model", "Stat3Store", "Stat3Sources", "Stat3Charts"],
            resources: [.process("Resources")]
        ),
        .executableTarget(
            name: "Stat3App",
            dependencies: ["Stat3UI", "Stat3Model"]
        ),
        .executableTarget(
            name: "Stat3Probe",
            dependencies: ["Stat3Sources", "Stat3Model"]
        ),
        .testTarget(name: "Stat3ModelTests", dependencies: ["Stat3Model"]),
        .testTarget(name: "Stat3StoreTests", dependencies: ["Stat3Store", "Stat3Model"]),
        .testTarget(name: "Stat3SourcesTests", dependencies: ["Stat3Sources", "Stat3Model"]),
        .testTarget(name: "Stat3ChartsTests", dependencies: ["Stat3Charts", "Stat3Model"]),
        .testTarget(
            name: "Stat3UITests",
            dependencies: ["Stat3UI", "Stat3Store", "Stat3Sources", "Stat3Charts", "Stat3Model"]
        ),
    ]
)
