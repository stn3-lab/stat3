import XCTest
@testable import Stat3Harness

final class LayerImportsTests: XCTestCase {
    private func findings(_ tree: FixtureTree) -> [Finding] {
        tree.rawFindings(LayerImportsCheck())
    }

    func testUnauthorizedImportsAreReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        try tree.write("Sources/Stat3Model/Bad.swift", "import AppKit\n")
        XCTAssertTrue(findings(tree).contains { $0.message.contains("must not import AppKit") })

        try tree.write("Sources/Stat3Model/Bad.swift", "import Stat3Store\n")
        XCTAssertTrue(findings(tree).contains { $0.message.contains("must not import Stat3Store") })
    }

    func testDocumentedImportsAndTheDarwinExceptionPass() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        try tree.write(
            "Sources/Stat3App/App.swift",
            "import AppKit\nimport ServiceManagement\nimport Stat3UI\nimport Stat3Model\n"
        )
        try tree.write("Sources/Stat3Probe/Probe.swift", "import Darwin\nimport Stat3Sources\n")
        try tree.write("Sources/Stat3Model/SensorNameTable.swift", "import Darwin\n")
        XCTAssertTrue(findings(tree).isEmpty, findings(tree).map(\.description).joined(separator: "\n"))

        try tree.write("Sources/Stat3Model/Other.swift", "import Darwin\n")
        XCTAssertEqual(findings(tree).map(\.path), ["Sources/Stat3Model/Other.swift"])
    }

    func testTheTableIsParsedFromTheArchitectureDocument() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        let old = "| `Stat3Model` | — | `Foundation` |"
        let new = "| `Stat3Model` | — | `Foundation`, `AppKit` |"
        try tree.write(
            "docs/ARCHITECTURE.md",
            CleanTree.architecture.replacingOccurrences(of: old, with: new)
        )
        try tree.write("Sources/Stat3Model/Allowed.swift", "import AppKit\n")
        XCTAssertTrue(findings(tree).isEmpty, findings(tree).map(\.description).joined(separator: "\n"))
    }

    func testMissingWrongSectionAndMalformedTablesAreReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        try tree.write("docs/ARCHITECTURE.md", "# Architecture\n\n## 2. Layers\n\nNo table.\n")
        XCTAssertTrue(findings(tree).contains { $0.message.contains("no layer table") })

        try tree.write(
            "docs/ARCHITECTURE.md",
            CleanTree.architecture.replacingOccurrences(
                of: "## 2. Layers and module graph", with: "## 3. Layers and module graph"
            )
        )
        XCTAssertTrue(findings(tree).contains { $0.message.contains("section `## 2` is missing") })

        try tree.write(
            "docs/ARCHITECTURE.md",
            CleanTree.architecture.replacingOccurrences(
                of: "| `Stat3Model` | — | `Foundation` |",
                with: "| `Stat3Model` | `Foundation` |"
            )
        )
        XCTAssertTrue(findings(tree).contains { $0.message.contains("row is malformed") })

        try tree.write(
            "docs/ARCHITECTURE.md",
            CleanTree.architecture.replacingOccurrences(
                of: "| Target | Internal dependencies | Platform imports |\n| --- | --- | --- |",
                with: "| Target | Internal dependencies | Platform imports |"
            )
        )
        XCTAssertTrue(findings(tree).contains { $0.message.contains("not followed immediately") })
    }

    func testSQLiteInTheUIIsRejectedEvenIfTheTableAllowsIt() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        let old = "`Foundation`, `AppKit`, `QuartzCore` |"
        let new = "`Foundation`, `AppKit`, `QuartzCore`, `SQLite3` |"
        try tree.write(
            "docs/ARCHITECTURE.md",
            CleanTree.architecture.replacingOccurrences(of: old, with: new)
        )
        try tree.write("Sources/Stat3UI/Bad.swift", "import SQLite3\n")
        XCTAssertTrue(findings(tree).contains { $0.message.contains("runs no SQL") })
    }

    func testPackageAndSectionTwoDriftIsReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        try tree.write(
            "Package.swift",
            CleanTree.package.replacingOccurrences(
                of: "        .target(name: \"Stat3Model\"),",
                with: "        .target(name: \"Stat3Model\"),\n        .target(name: \"Stat3Extra\"),"
            )
        )
        XCTAssertTrue(findings(tree).contains { $0.message.contains("Stat3Extra") })

        try tree.write(
            "Package.swift",
            CleanTree.package.replacingOccurrences(
                of: "        .target(name: \"Stat3Charts\", dependencies: [\"Stat3Model\"]),\n",
                with: ""
            )
        )
        XCTAssertTrue(findings(tree).contains { $0.message.contains("Stat3Charts") })

        try tree.write(
            "Package.swift",
            CleanTree.package.replacingOccurrences(
                of: ".target(name: \"Stat3Store\", dependencies: [\"Stat3Model\"])",
                with: ".target(name: \"Stat3Store\", dependencies: [])"
            )
        )
        XCTAssertTrue(findings(tree).contains { $0.message.contains("§2 says Stat3Store depends on") })
    }

    func testUnlistedTargetAndCommentedImport() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        try tree.write("Sources/NewLayer/File.swift", "import Foundation\n")
        XCTAssertTrue(findings(tree).contains { $0.message.contains("NewLayer") })
        try tree.remove("Sources/NewLayer/File.swift")

        try tree.write(
            "Sources/Stat3Model/Bad.swift",
            "// import AppKit\n/* import SQLite3 */\nlet value = 1\n"
        )
        XCTAssertTrue(findings(tree).isEmpty, findings(tree).map(\.description).joined(separator: "\n"))
    }

    func testFastRunReadsOnlyItsPaths() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write("Sources/Stat3Model/Bad.swift", "import AppKit\n")

        let scoped = LayerImportsCheck().run(
            in: tree.repository, paths: ["Sources/Stat3Model/Model.swift"]
        )
        XCTAssertTrue(scoped.isEmpty, "a fast run read a file outside its paths")
        XCTAssertTrue(
            LayerImportsCheck().run(in: tree.repository, paths: []).contains {
                $0.path == "Sources/Stat3Model/Bad.swift"
            }
        )
    }

    func testUnauthorizedExternalPackageDependenciesAreReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        try tree.write(
            "Package.swift",
            CleanTree.package.replacingOccurrences(
                of: "    name: \"Fixture\",",
                with: """
                    name: "Fixture",
                    dependencies: [
                        .package(url: "https://github.com/apple/swift-log.git", from: "1.0.0"),
                    ],
                """
            )
        )
        let topLevelFindings = findings(tree)
        XCTAssertTrue(
            topLevelFindings.contains {
                $0.path == "Package.swift" && $0.line != nil && $0.message.contains("unauthorized external SwiftPM dependency")
            },
            topLevelFindings.map(\.description).joined(separator: "\n")
        )

        try tree.write(
            "Package.swift",
            CleanTree.package + "\npackage.dependencies.append(.package(path: \"../Other\"))\n"
        )
        XCTAssertTrue(
            findings(tree).contains { $0.path == "Package.swift" && $0.message.contains("unauthorized external SwiftPM dependency") }
        )

        try tree.write(
            "Package.swift",
            CleanTree.package.replacingOccurrences(
                of: "    name: \"Fixture\",",
                with: "    name: \"Fixture\",\n    dependencies: [],"
            )
        )
        XCTAssertTrue(findings(tree).isEmpty, findings(tree).map(\.description).joined(separator: "\n"))
    }

    func testMultilineTargetDeclarationsAreParsed() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        try tree.write(
            "Package.swift",
            CleanTree.package.replacingOccurrences(
                of: "        .target(name: \"Stat3Store\", dependencies: [\"Stat3Model\"]),",
                with: """
                        .target(
                            name: "Stat3Store",
                            dependencies: [
                                "Stat3Model",
                            ]
                        ),
                """
            )
        )
        XCTAssertTrue(findings(tree).isEmpty, findings(tree).map(\.description).joined(separator: "\n"))

        try tree.write(
            "Package.swift",
            CleanTree.package.replacingOccurrences(
                of: "        .target(name: \"Stat3Store\", dependencies: [\"Stat3Model\"]),",
                with: """
                        .target(
                            name: "Stat3Store",
                            dependencies: ["Stat3Model"]),
                """
            )
        )
        XCTAssertTrue(findings(tree).isEmpty, findings(tree).map(\.description).joined(separator: "\n"))

        try tree.write(
            "Package.swift",
            CleanTree.package.replacingOccurrences(
                of: "        .target(name: \"Stat3Store\", dependencies: [\"Stat3Model\"]),",
                with: """
                        .target(name: "Stat3Store",
                            dependencies: []
                        ),
                """
            )
        )
        XCTAssertTrue(findings(tree).contains { $0.message.contains("§2 says Stat3Store depends on") })

        try tree.write(
            "Package.swift",
            CleanTree.package.replacingOccurrences(
                of: "        .target(name: \"Stat3Model\"),",
                with: """
                        .target(name: "Stat3Model"),
                        .target(
                            name: "Stat3Extra",
                            dependencies: []
                        ),
                """
            )
        )
        XCTAssertTrue(findings(tree).contains { $0.message.contains("Stat3Extra") })
    }

    func testSwift6AccessLevelAndSemicolonSeparatedImportsAreReported() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        let forbiddenImports = [
            "private import AppKit",
            "internal import AppKit",
            "package import AppKit",
            "public import AppKit",
            "fileprivate import AppKit",
            "@_implementationOnly import AppKit",
            "@preconcurrency import AppKit",
            "@preconcurrency public import AppKit",
            "import Foundation; import AppKit",
            "let x = 1; private import AppKit",
        ]
        for line in forbiddenImports {
            try tree.write("Sources/Stat3Model/Bad.swift", line + "\n")
            XCTAssertTrue(
                findings(tree).contains { $0.message.contains("must not import AppKit") },
                "expected AppKit finding for: \(line)"
            )
        }
        try tree.remove("Sources/Stat3Model/Bad.swift")

        try tree.write("Sources/Stat3UI/Bad.swift", "import Foundation; @_implementationOnly import SQLite3\n")
        XCTAssertTrue(findings(tree).contains { $0.message.contains("runs no SQL") })
        try tree.remove("Sources/Stat3UI/Bad.swift")

        try tree.write("Sources/Stat3Model/Safe.swift", "import Foundation\nlet note = \"a; private import AppKit\"\n")
        XCTAssertTrue(findings(tree).isEmpty, findings(tree).map(\.description).joined(separator: "\n"))
    }
}
