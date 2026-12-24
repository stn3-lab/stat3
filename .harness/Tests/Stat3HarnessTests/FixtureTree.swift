import Foundation
import Stat3Harness

struct FixtureTree {
    let root: URL

    init(files: [String: String] = [:]) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("stat3-harness-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (path, text) in files {
            try write(path, text)
        }
    }

    var repository: Repository { Repository(root: root) }

    func write(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    func remove(_ path: String) throws {
        try FileManager.default.removeItem(at: root.appendingPathComponent(path))
    }

    func destroy() {
        try? FileManager.default.removeItem(at: root)
    }

    func findings(_ check: any HarnessCheck) -> [String] {
        check.run(in: repository, paths: []).map { "\($0.path): \($0.message)" }
    }

    func rawFindings(_ check: any HarnessCheck) -> [Finding] {
        check.run(in: repository, paths: [])
    }
}

enum CleanTree {
    static var architecture: String {
        """
        # Architecture
        ## 2. Layers and module graph
        | Target | Internal dependencies | Platform imports |
        | --- | --- | --- |
        | `Stat3Model` | — | `Foundation` |
        | `Stat3Store` | `Stat3Model` | `Foundation`, `SQLite3` |
        | `Stat3Sources` | `Stat3Model` | `Foundation`, `Darwin`, `Network` |
        | `Stat3Charts` | `Stat3Model` | `Foundation`, `AppKit` |
        | `Stat3UI` | `Stat3Model`, `Stat3Store`, `Stat3Sources`, `Stat3Charts` | `Foundation`, `AppKit`, `QuartzCore` |
        | `Stat3App` | `Stat3UI`, `Stat3Model` | `Foundation`, `AppKit`, `ServiceManagement` |
        | `Stat3Probe` | `Stat3Sources`, `Stat3Model` | `Foundation`, `Darwin` |
        One file may import one module its target does not list.
        | File | Import | Reason |
        | --- | --- | --- |
        | `Sources/Stat3Model/SensorNameTable.swift` | `Darwin` | Reads the model with `sysctl`. |
        """
    }

    static var package: String {
        """
        import PackageDescription
        let package = Package(
            name: "Fixture",
            targets: [
                .target(name: "Stat3Model"),
                .target(name: "Stat3Store", dependencies: ["Stat3Model"]),
                .target(name: "Stat3Sources", dependencies: ["Stat3Model"]),
                .target(name: "Stat3Charts", dependencies: ["Stat3Model"]),
                .target(name: "Stat3UI", dependencies: ["Stat3Model", "Stat3Store", "Stat3Sources", "Stat3Charts"]),
                .executableTarget(name: "Stat3App", dependencies: ["Stat3UI", "Stat3Model"]),
                .executableTarget(name: "Stat3Probe", dependencies: ["Stat3Sources", "Stat3Model"]),
            ]
        )
        """
    }

    static var receiver: String {
        """
        import Foundation
        import Network

        final class OTLPReceiver {
            func start() {
                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = .hostPort(
                    host: NWEndpoint.Host("127.0.0.1"),
                    port: 4318
                )
                let listener = NWListener(using: parameters)
            }
        }
        """
    }

    static var publicIP: String {
        """
        import Foundation

        final class PublicIPService {
            let a = URL(string: "https://ipv4.icanhazip.com")
            let b = URL(string: "https://ipv6.icanhazip.com")
            let session = URLSession.shared
            let delegate = NoRedirectDelegate()
        }

        private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
            func urlSession(
                _ session: URLSession,
                task: URLSessionTask,
                willPerformHTTPRedirection response: HTTPURLResponse,
                newRequest request: URLRequest
            ) async -> URLRequest? {
                nil
            }
        }
        """
    }

    static var coordinator: String {
        """
        import Foundation

        final class AppCoordinator {
            let revision = 0
        }
        """
    }

    static var files: [String: String] {
        [
            "AGENTS.md": "# Fixture guide\n\nRead `docs/ARCHITECTURE.md` before a structural change.\n",
            "README.md": "# Fixture\n\nSee [architecture](docs/ARCHITECTURE.md).\n",
            "docs/ARCHITECTURE.md": architecture,
            "Sources/Stat3Model/Model.swift": "import Foundation\n\nstruct Model {}\n",
            "Sources/Stat3Sources/OTLPReceiver.swift": receiver,
            "Sources/Stat3Sources/PublicIPService.swift": publicIP,
            "Sources/Stat3UI/AppCoordinator.swift": coordinator,
            "Tests/ThingTests.swift": "import XCTest\n\nfinal class ThingTests: XCTestCase {\n    func testTheThing() {}\n}\n",
            "scripts/build-app.sh": "#!/bin/bash\nset -euo pipefail\n",
            "Package.swift": package,
        ]
    }
}
