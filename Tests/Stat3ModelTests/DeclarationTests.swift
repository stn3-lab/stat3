import XCTest
@testable import Stat3Model

/// A declaration file is the contract a third-party source uses to describe its own metrics and
/// charts. These tests are the contract's rules: what decodes, what is refused, and that a chart
/// is installed once rather than on every launch.
final class DeclarationTests: XCTestCase {
    private let file = #"{"schemaVersion":1,"source":"otlp","title":"Build bot","metrics":[{"name":"build.queue","title":"Build queue","unit":"%","shape":"scalar","instrument":"gauge","semantics":"count","format":{"kind":"percent","fractionDigits":0}}],"charts":[{"id":"build.queue.menu","title":"Queue","chart":"value","surface":"menuBar","metrics":[{"name":"build.queue"}]}]}"#

    private typealias M = ModelTestSupport

    private func decode(_ text: String) throws -> SourceDeclaration { try M.decode(SourceDeclaration.self, text) }
    private func decodeReplacing(_ target: String, with replacement: String) throws -> SourceDeclaration {
        try decode(file.replacingOccurrences(of: target, with: replacement))
    }
    private func install(_ declaration: SourceDeclaration, into config: Configuration = Configuration(layouts: [])) -> (configuration: Configuration, installed: [Card]) {
        DeclaredChartInstaller.install([declaration], into: config)
    }

    func testACompleteFileDecodesAndInvalidDeclarationsAreRefused() throws {
        let declaration = try decode(file)
        XCTAssertTrue(declaration.source == "otlp" && declaration.title == "Build bot" && declaration.metrics.count == 1
                      && declaration.metrics[0].title == "Build queue" && declaration.metrics[0].unit == .percent
                      && declaration.metrics[0].format?.metricFormat == .percent(fractionDigits: 0)
                      && declaration.charts.first?.surface == .menuBar && declaration.isInstallable)
        XCTAssertTrue(declaration.metrics[0].display.title == .literal("Build queue") && declaration.metrics[0].display.format == .percent(fractionDigits: 0))

        for (target, replacement, expectedMessage) in [
            (#""chart":"value""#, #""chart":"line""#, "cannot live on menuBar"),
            (#""chart":"value""#, #""chart":"mirroredBars""#, "takes 2...2"),
            (#""metrics":[{"name":"build.queue"}]"#, #""metrics":[{"name":"build.missing"}]"#, "build.missing is not declared"),
            (#""instrument":"gauge""#, #""instrument":"gauge","temporality":"cumulative""#, "descriptor is inconsistent"),
        ] {
            let invalid = try decodeReplacing(target, with: replacement)
            XCTAssertFalse(invalid.isInstallable)
            XCTAssertTrue(invalid.issues().contains { $0.message.contains(expectedMessage) }, "\(invalid.issues())")
        }
    }

    func testInstallingAddsOnceAndDoesNotReinstallRemovedChart() throws {
        let declaration = try decode(file)
        let (configuration, installed) = install(declaration)
        let card = try XCTUnwrap(configuration.layout(for: .menuBar)?.cards.first)
        XCTAssertTrue(installed.count == 1 && card.origin == "otlp|build.queue.menu" && card.primaryChart?.chart == .value
                      && card.primaryChart?.title == .literal("Queue")
                      && card.primaryChart?.metrics == [MetricRef(source: "otlp", resource: .all, name: "build.queue")])

        let second = install(declaration, into: configuration)
        XCTAssertTrue(second.installed.isEmpty && second.configuration.layout(for: .menuBar)?.cards.count == 1)

        var edited = configuration, menuBar = try XCTUnwrap(edited.layout(for: .menuBar))
        menuBar.cards.removeAll()
        edited.setLayout(menuBar)
        let afterRemove = install(declaration, into: edited)
        XCTAssertTrue(afterRemove.installed.isEmpty && afterRemove.configuration.layout(for: .menuBar)?.cards.count == 0
                      && afterRemove.configuration.installedDeclarations == ["otlp|build.queue.menu"])

        let roundTripped = Configuration(layouts: [SurfaceLayout(surface: .menuBar)], installedDeclarations: ["otlp|one"])
        XCTAssertEqual(try M.roundTrip(roundTripped).installedDeclarations, ["otlp|one"])
        XCTAssertEqual(try M.decode(Configuration.self, #"{ "schemaVersion": 1, "layouts": [] }"#).installedDeclarations, [])
    }

    func testATitleKeyIsOptionalAndALiteralStaysLiteral() throws {
        let literal = try decode(file)
        XCTAssertTrue(literal.metrics[0].titleKey == nil && literal.metrics[0].displayTitle == .literal("Build queue")
                      && literal.charts[0].displayTitle == .literal("Queue"))

        let keyedText = file
            .replacingOccurrences(of: #""title":"Build queue""#, with: #""title":"Build queue","titleKey":"stat3.preset.local_ai.requests""#)
            .replacingOccurrences(of: #""title":"Queue""#, with: #""title":"Queue","titleKey":"stat3.preset.local_ai.requests""#)
        let keyed = try decode(keyedText), expected: DisplayText = .localized("stat3.preset.local_ai.requests")
        XCTAssertTrue(keyed.isInstallable)
        XCTAssertEqual([keyed.metrics[0].displayTitle, keyed.metrics[0].display.title, keyed.charts[0].displayTitle], [expected, expected, expected])
    }

    func testSchemaVersion2CardsDecodeAndUnknownFutureVersionIsRefused() throws {
        let v2 = #"{"schemaVersion":2,"source":"otlp","title":"Build bot","metrics":[{"name":"build.queue","title":"Build queue","unit":"%","shape":"scalar","instrument":"gauge","semantics":"count"}],"cards":[{"id":"build.queue.menu","title":"Queue","surface":"menuBar","layout":{"chart":"value","metrics":[{"name":"build.queue"}]}}]}"#
        let decoded = try decode(v2)
        XCTAssertEqual(decoded.schemaVersion, SourceDeclaration.currentSchemaVersion)
        XCTAssertTrue(decoded.isInstallable, "\(decoded.issues())")
        XCTAssertEqual(decoded.charts.first?.chart, .value)
        XCTAssertEqual(decoded.charts.first?.surface, .menuBar)
        XCTAssertEqual(try M.roundTrip(decoded), decoded)

        let futureDecl = try decode(v2.replacingOccurrences(of: #""schemaVersion":2"#, with: #""schemaVersion":99"#))
        XCTAssertFalse(futureDecl.isInstallable)
        XCTAssertTrue(futureDecl.issues().contains { $0.path == "schemaVersion" })
    }

    func testDeclaredChartRejectsWhitespaceOnlyIDAndTitle() throws {
        let ref = DeclaredRef(name: "build.queue")
        for (id, title, titleKey, valid) in [
            ("   \t\n ", "Queue" as String?, nil as LocalizationKey?, false),
            ("build.queue.menu", "   \t\n ", nil, false),
            ("build.queue.menu", nil, nil, true),
            ("build.queue.menu", "   ", "stat3.preset.local_ai.requests", true),
        ] {
            XCTAssertEqual(DeclaredChart(id: id, title: title, titleKey: titleKey, chart: .value, surface: .menuBar, metrics: [ref]).isValid, valid)
        }
        for (target, replacement) in [
            (#""id":"build.queue.menu""#, #""id":"  \n\t  ""#),
            (#""title":"Queue""#, #""title":"  \n\t  ""#),
        ] {
            XCTAssertFalse(try decodeReplacing(target, with: replacement).isInstallable)
        }
    }

    func testValidateTitleRejectsNewlineOnlyDeclarationAndMetricTitles() throws {
        for (target, replacement, expectedPath) in [
            (#""title":"Build bot""#, #""title":"\n""#, "title"),
            (#""title":"Build queue""#, #""title":"\n""#, "metrics[0].title"),
        ] {
            let declaration = try decodeReplacing(target, with: replacement)
            XCTAssertFalse(declaration.isInstallable)
            XCTAssertTrue(
                declaration.issues().contains { $0.path == expectedPath && $0.message == "title cannot be blank" },
                "expected blank title issue at \(expectedPath), got \(declaration.issues())"
            )
        }
    }

    func testDockValueDeclarationAllowsTwoMetricsAndReplacesFactoryCard() throws {
        let metricA = DeclaredMetric(name: "build.queue", title: "Queue", unit: .count, semantics: .count)
        let metricB = DeclaredMetric(name: "build.rate", title: "Rate", unit: .percent, semantics: .utilization)
        let metricC = DeclaredMetric(name: "build.errors", title: "Errors", unit: .count, semantics: .count)
        let refA = DeclaredRef(name: "build.queue"), refB = DeclaredRef(name: "build.rate"), refC = DeclaredRef(name: "build.errors")

        let dualDock = SourceDeclaration(
            source: "otlp", title: "Build bot", metrics: [metricA, metricB],
            charts: [DeclaredChart(id: "build.dock", title: "Queue", chart: .value, surface: .dock, metrics: [refA, refB])]
        )
        XCTAssertTrue(dualDock.isInstallable, "\(dualDock.issues())")

        let tripleDock = SourceDeclaration(
            source: "otlp", metrics: [metricA, metricB, metricC],
            charts: [DeclaredChart(id: "build.dock.three", chart: .value, surface: .dock, metrics: [refA, refB, refC])]
        )
        XCTAssertTrue(tripleDock.issues().contains { $0.message.contains("takes 1...2") })

        let dualMenuBar = SourceDeclaration(
            source: "otlp", metrics: [metricA, metricB],
            charts: [DeclaredChart(id: "build.menu.two", chart: .value, surface: .menuBar, metrics: [refA, refB])]
        )
        XCTAssertTrue(dualMenuBar.issues().contains { $0.message.contains("takes 1...1") })

        let (updated, installed) = install(dualDock, into: .factory)
        XCTAssertEqual(installed.count, 1)
        XCTAssertTrue(updated.isValid)
        let dockCards = try XCTUnwrap(updated.layout(for: .dock)?.cards)
        XCTAssertEqual(dockCards.count, 1)
        XCTAssertEqual(dockCards.first?.origin, "otlp|build.dock")
        XCTAssertEqual(dockCards.first?.primaryChart?.metrics.count, 2)

        let (fresh, freshInstalled) = install(dualDock)
        XCTAssertEqual(freshInstalled.count, 1)
        XCTAssertEqual(fresh.layout(for: .dock)?.cards.first?.origin, "otlp|build.dock")
    }

    func testPublicExampleDeclarationDecodesAndInstallsCleanly() throws {
        let exampleURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("examples/custom-source-declaration.json")
        let data = try Data(contentsOf: exampleURL)
        let declaration = try JSONDecoder().decode(SourceDeclaration.self, from: data)

        XCTAssertEqual(declaration.schemaVersion, SourceDeclaration.currentSchemaVersion)
        XCTAssertEqual(declaration.source, "otlp")
        XCTAssertTrue(declaration.isInstallable, "\(declaration.issues())")
        XCTAssertEqual(declaration.metrics.count, 3)
        XCTAssertEqual(declaration.charts.count, 3)

        let (configuration, installed) = install(declaration)
        XCTAssertEqual(installed.count, 3)
        XCTAssertTrue(configuration.isValid)
        XCTAssertEqual(configuration.layout(for: .popup)?.cards.count, 2)
        XCTAssertEqual(configuration.layout(for: .menuBar)?.cards.count, 1)
    }
}
