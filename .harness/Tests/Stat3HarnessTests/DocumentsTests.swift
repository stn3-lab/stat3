import XCTest
@testable import Stat3Harness

final class DocumentsTests: XCTestCase {
    private func findings(_ tree: FixtureTree) -> [Finding] {
        tree.rawFindings(DocumentsCheck())
    }

    func testGuideAndReadmeBudgets() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        let exact = (1...80).map { "Line \($0)." }.joined(separator: "\n")
        try tree.write("AGENTS.md", exact + "\n")
        XCTAssertFalse(findings(tree).contains { $0.message.contains("budget is 80") })

        try tree.write("AGENTS.md", exact + "\nOne more.\n")
        XCTAssertTrue(findings(tree).contains { $0.path == "AGENTS.md" && $0.message.contains("budget is 80") })

        let longReadme = "# Fixture\n\n" + String(repeating: "Line.\n", count: 261)
        try tree.write("README.md", longReadme)
        XCTAssertTrue(findings(tree).contains { $0.path == "README.md" && $0.message.contains("budget is 260") })

        try tree.remove("AGENTS.md")
        XCTAssertTrue(findings(tree).contains { $0.path == "AGENTS.md" && $0.message.contains("missing") })
    }

    func testOnlyRootAGENTSGuideIsAllowed() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        try tree.write("Sources/Stat3Model/AGENTS.md", "# Model\n")
        XCTAssertTrue(findings(tree).contains { $0.message.contains("only the root") })

        try tree.write("Sources/Stat3Model/AGENTS.md", "# Model\n")
        try tree.write("Sources/Stat3Model/Nested/Agents.md", "# Nested\n")
        XCTAssertTrue(findings(tree).contains { $0.path.hasSuffix("Agents.md") && $0.message.contains("exactly") })
    }

    func testLinksResolveAgainstTheWorkingTree() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        try tree.write("README.md", "# Fixture\n\n[gone](missing.md)\n")
        XCTAssertTrue(findings(tree).contains { $0.message.contains("missing.md") })

        try tree.write("README.md", "# Fixture\n\n[docs](docs)\n")
        XCTAssertTrue(findings(tree).contains { $0.message.contains("not a file") })

        try tree.write("README.md", "# Fixture\n\n[out](../../../outside.md)\n")
        XCTAssertTrue(findings(tree).contains { $0.message.contains("escapes above") })

        try tree.write("README.md", "# Fixture\n\n[anchor](docs/ARCHITECTURE.md#no-such)\n")
        XCTAssertTrue(findings(tree).contains { $0.message.contains("matches no heading") })

        try tree.write("README.md", "# Fixture\n\n[arch](<docs/ARCHITECTURE.md>)\n")
        XCTAssertTrue(findings(tree).isEmpty, findings(tree).map(\.description).joined(separator: "\n"))

        try tree.write("docs/RELEASE.md", "# Release\n")
        try tree.write("README.md", "# Fixture\n\n[release](docs/RELEASE.md)\n")
        XCTAssertTrue(findings(tree).isEmpty, "an uncommitted file is part of the working tree")
    }

    func testCitationsMustNameLiveTests() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        try tree.write("README.md", "# Fixture\n\nSee `ThingTests.testGone`.\n")
        XCTAssertTrue(findings(tree).contains { $0.message.contains("cites a missing test") })

        try tree.write("README.md", "# Fixture\n\nSee `OtherTests.testTheThing`.\n")
        XCTAssertTrue(findings(tree).contains { $0.message.contains("is in ThingTests") })
    }

    func testEnglishOutsideCodeAndLocalizedResources() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        try tree.write(
            "README.md",
            "# Fixture\n\nUse `Stat3` for \u{8FD9}\u{662F}\u{4E2D}\u{6587}\u{3002}\n"
        )
        XCTAssertTrue(findings(tree).contains { $0.path == "README.md" && $0.message.contains("non-English") })

        try tree.write("README.md", "# Fixture\n\n`\u{4E2D}\u{6587}`\n")
        XCTAssertTrue(findings(tree).isEmpty, "inline code is not prose")

        for word in ["\u{043F}\u{0440}\u{0438}\u{0432}\u{0435}\u{0442}.", "\u{03BB}\u{03CC}\u{03B3}\u{03BF}\u{03C2}"] {
            try tree.write("README.md", "# Fixture\n\nA \(word) word.\n")
            XCTAssertTrue(findings(tree).contains { $0.message.contains("non-English") })
        }

        try tree.write("Sources/Stat3UI/Resources/zh-Hans.json", "{\"title\": \"\u{5B8C}\u{6210}\"}\n")
        XCTAssertFalse(findings(tree).contains { $0.path == "Sources/Stat3UI/Resources/zh-Hans.json" })

        try tree.write("README.zh-CN.md", "# Stat3\n\n\u{7B80}\u{4F53}\u{4E2D}\u{6587}\u{8BF4}\u{660E}\u{3002}\n")
        try tree.write("docs/LAUNCH_KIT.md", "# Launch Kit\n\n\u{4E2D}\u{6587}\u{8349}\u{7A3F}\u{3002}\n")
        try tree.write(
            "README.md",
            "# Fixture\n\nEnglish | [\u{7B80}\u{4F53}\u{4E2D}\u{6587}](README.zh-CN.md)\n"
        )
        XCTAssertTrue(findings(tree).isEmpty, findings(tree).map(\.description).joined(separator: "\n"))
    }

    func testStaleFactsAndDraftFilenames() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        try tree.write("docs/ARCHITECTURE.md", "# Architecture\n\nThe suite runs 900 tests today.\n")
        XCTAssertTrue(findings(tree).contains { $0.message.contains("fact that expires") })

        try tree.write("README.md", "# Fixture\n\nStatus: done 2026-11-24.\n")
        XCTAssertTrue(findings(tree).contains { $0.path == "README.md" && $0.message.contains("fact that expires") })

        try tree.write("docs/wip-idea.md", "# Idea\n")
        XCTAssertTrue(findings(tree).contains { $0.path == "docs/wip-idea.md" })
    }

    func testTestNamesRecognizesSingleLineMainActorAndSwiftTesting() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        try tree.write(
            "Tests/SingleLineMainActorTests.swift",
            """
            import XCTest

            @MainActor final class SingleLineMainActorTests: XCTestCase {
                func testMainActorCase() {}
            }
            """
        )
        try tree.write(
            "Tests/SwiftTestingSuiteTests.swift",
            """
            import Testing

            @Suite struct SwiftTestingSuiteTests {
                @Test func checksDirectBehavior() {}

                @Test("custom label")
                func testLabeledBehavior() {}

                @Test
                @MainActor
                func multilineBehavior() {}
            }
            """
        )

        let names = DocumentsCheck.testNames(in: tree.repository)
        XCTAssertEqual(names["testMainActorCase"], ["SingleLineMainActorTests"])
        XCTAssertEqual(names["checksDirectBehavior"], ["SwiftTestingSuiteTests"])
        XCTAssertEqual(names["testLabeledBehavior"], ["SwiftTestingSuiteTests"])
        XCTAssertEqual(names["multilineBehavior"], ["SwiftTestingSuiteTests"])

        try tree.write(
            "README.md",
            "# Fixture\n\nSee `SingleLineMainActorTests.testMainActorCase` and `SwiftTestingSuiteTests.testLabeledBehavior`.\n"
        )
        XCTAssertTrue(findings(tree).isEmpty, findings(tree).map(\.description).joined(separator: "\n"))
    }

    func testMarkdownLinksInsideInlineCodeAreIgnored() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        XCTAssertEqual(DocumentsCheck.linkTargets(in: "Use `[gone](missing.md)` syntax."), [])
        XCTAssertEqual(DocumentsCheck.linkTargets(in: "Use ``[gone](missing.md)`` syntax."), [])
        XCTAssertEqual(
            DocumentsCheck.linkTargets(in: "See [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) and `[gone](missing.md)`."),
            ["docs/ARCHITECTURE.md"]
        )

        try tree.write(
            "README.md",
            "# Fixture\n\nUse `[gone](missing.md)` and ``[also-gone](missing2.md)`` with [`ARCHITECTURE.md`](docs/ARCHITECTURE.md).\n"
        )
        XCTAssertTrue(findings(tree).isEmpty, findings(tree).map(\.description).joined(separator: "\n"))

        try tree.write(
            "README.md",
            "# Fixture\n\nSkip `[ok](docs/ARCHITECTURE.md)` but check [real](missing.md).\n"
        )
        let messages = findings(tree).map(\.message)
        XCTAssertTrue(messages.contains { $0.contains("missing.md") })
    }

    func testDuplicateMethodNamesAcrossClassesMatchQualifiedAndUnqualifiedCitations() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        try tree.write(
            "Tests/AlphaTests.swift",
            """
            import XCTest
            final class AlphaTests: XCTestCase {
                func testSharedBehavior() {}
            }
            """
        )
        try tree.write(
            "Tests/BetaTests.swift",
            """
            import XCTest
            final class BetaTests: XCTestCase {
                func testSharedBehavior() {}
            }
            """
        )

        let names = DocumentsCheck.testNames(in: tree.repository)
        XCTAssertEqual(names["testSharedBehavior"], ["AlphaTests", "BetaTests"])

        try tree.write(
            "README.md",
            "# Fixture\n\nSee `AlphaTests.testSharedBehavior`, `BetaTests.testSharedBehavior`, and `testSharedBehavior`.\n"
        )
        XCTAssertTrue(findings(tree).isEmpty, findings(tree).map(\.description).joined(separator: "\n"))

        try tree.write("README.md", "# Fixture\n\nSee `GammaTests.testSharedBehavior`.\n")
        let messages = findings(tree).map(\.message)
        XCTAssertTrue(messages.contains { $0.contains("AlphaTests, BetaTests") && $0.contains("GammaTests") })
    }

    func testNestedHelperClassesPreserveEnclosingScopeAndExtensionTestsAreParsed() throws {
        let tree = try FixtureTree(files: CleanTree.files)
        defer { tree.destroy() }

        try tree.write(
            "Tests/ScopedTests.swift",
            """
            import XCTest

            final class ScopedTests: XCTestCase {
                private final class HelperStub {
                    func testHelperMethodShouldNotRegister() {}
                }

                func testAfterNestedHelper() {
                    func testLocalClosureHelper() {}
                    _ = testLocalClosureHelper
                }
            }

            extension ScopedTests {
                func testDefinedInExtension() {}
            }
            """
        )

        let names = DocumentsCheck.testNames(in: tree.repository)
        XCTAssertEqual(names["testAfterNestedHelper"], ["ScopedTests"])
        XCTAssertEqual(names["testDefinedInExtension"], ["ScopedTests"])
        XCTAssertNil(names["testHelperMethodShouldNotRegister"])
        XCTAssertNil(names["testLocalClosureHelper"])

        try tree.write(
            "README.md",
            "# Fixture\n\nSee `ScopedTests.testAfterNestedHelper` and `ScopedTests.testDefinedInExtension`.\n"
        )
        XCTAssertTrue(findings(tree).isEmpty, findings(tree).map(\.description).joined(separator: "\n"))
    }
}
