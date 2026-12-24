import XCTest
@testable import Stat3Harness

final class HarnessTests: XCTestCase {
    private var repository: Repository {
        Repository(root: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Stat3HarnessTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // .harness
            .deletingLastPathComponent())  // repository root
    }

    func testEveryCheckIsCleanOnThisRepository() throws {
        let findings = HarnessRegistry.run(in: repository)
        XCTAssertTrue(
            findings.isEmpty,
            findings.map(\.description).joined(separator: "\n\n")
        )
    }

    func testTheRegistryHasExactlyThreeSensors() throws {
        XCTAssertEqual(
            HarnessRegistry.checks.map(\.id),
            ["layers", "source-guards", "documents"]
        )
    }

    func testBuildProductsAreNeverScanned() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        try tree.write("Sources/Stat3Model/.build/Generated.swift", "import AppKit\n")
        try tree.write("build/Generated.swift", "import AppKit\n")

        let findings = tree.rawFindings(LayerImportsCheck())
        XCTAssertTrue(findings.isEmpty, findings.map(\.description).joined(separator: "\n"))
    }

    func testAWorkingTreeFileResolvesButADirectoryDoesNot() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }
        XCTAssertFalse(tree.repository.exists("docs"))
        XCTAssertTrue(tree.repository.exists("docs/ARCHITECTURE.md"))

        try tree.write("docs/RELEASE.md", "# Release\n")
        XCTAssertTrue(tree.repository.exists("docs/RELEASE.md"))
    }

    func testACleanRunKeepsItsPassLineAndExitZero() throws {
        let output = CheckOutput.clean(elapsedMilliseconds: 12)
        XCTAssertEqual(output.exitCode, 0)
        XCTAssertEqual(output.text, "all checks clean in 12 ms")
    }

    func testAFindingExitsOneWithLocationAndFix() throws {
        let finding = Finding(
            path: "docs/example.md", line: 3,
            message: "link target `gone.md` is not a file in the working tree",
            fix: "point at the file where it lives now, or remove the link"
        )
        let output = CheckOutput.findings([finding])
        XCTAssertEqual(output.exitCode, 1)
        XCTAssertTrue(output.text.contains("docs/example.md:3"))
        XCTAssertTrue(output.text.contains("fix: point at the file"))
    }

    func testCLIParseConsumesRootFlagWithoutLeakingIntoFastPaths() {
        let relativeRoot = HarnessCLI.parse(
            ["check", "--fast", "Sources/Stat3Model/Model.swift", "--root", "./subdir"],
            currentDirectory: "/work"
        )
        XCTAssertEqual(
            relativeRoot,
            .check(root: URL(fileURLWithPath: "/work/subdir"), paths: ["Sources/Stat3Model/Model.swift"], profile: false)
        )

        let trailingSlashRoot = HarnessCLI.parse(
            ["check", "--fast", "--root", "/tmp/repo/", "/tmp/repo/Sources/Stat3Model/Model.swift", "--profile"],
            currentDirectory: "/work"
        )
        XCTAssertEqual(
            trailingSlashRoot,
            .check(root: URL(fileURLWithPath: "/tmp/repo"), paths: ["Sources/Stat3Model/Model.swift"], profile: true)
        )

        let equalsRoot = HarnessCLI.parse(
            ["--root=/tmp/repo", "check", "--fast", "Sources/Stat3Model/Model.swift"],
            currentDirectory: "/work"
        )
        XCTAssertEqual(
            equalsRoot,
            .check(root: URL(fileURLWithPath: "/tmp/repo"), paths: ["Sources/Stat3Model/Model.swift"], profile: false)
        )

        XCTAssertNil(HarnessCLI.parse(["check", "--fast", "--root", "/tmp/repo"], currentDirectory: "/work"))
        XCTAssertNil(HarnessCLI.parse(["check", "--all", "--root"], currentDirectory: "/work"))
    }

    func testCLIProfileLineFormatsSafelyWithoutForceUnwrap() {
        XCTAssertEqual(
            HarnessCLI.formatProfileLine(id: "layers", seconds: 0.0123),
            "  layers             12.3 ms\n"
        )
        XCTAssertEqual(
            HarnessCLI.formatProfileLine(id: "source-guards", seconds: 0.0045),
            "  source-guards       4.5 ms\n"
        )
        XCTAssertEqual(
            HarnessCLI.formatProfileLine(id: "very-long-sensor-identifier", seconds: 1.0),
            "  very-long-sensor-identifier 1000.0 ms\n"
        )
    }
}
