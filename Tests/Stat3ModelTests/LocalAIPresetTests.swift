import XCTest
@testable import Stat3Model

/// The built-in Local AI preset is a declaration file like any other: it must decode with no
/// validation issue, install its cards once, and never overwrite a file the user has edited.
final class LocalAIPresetTests: XCTestCase {
    func testTheShippedPresetDecodesWithoutIssues() throws {
        let declaration = try LocalAIPreset.declaration()

        XCTAssertEqual(declaration.source, "otlp")
        XCTAssertEqual(declaration.title, "Local AI")
        XCTAssertEqual(declaration.displayTitle, .localized(LocalAIPreset.titleKey))
        XCTAssertTrue(LocalAIPreset.isPreset(declaration))
        XCTAssertEqual(LocalAIPreset.smokeMetric, "ai.requests.active")
        XCTAssertTrue(declaration.metrics.contains { $0.name == LocalAIPreset.smokeMetric })
        XCTAssertEqual(declaration.metrics.count, 3)
        XCTAssertEqual(declaration.charts.count, 3)
        XCTAssertTrue(declaration.issues().isEmpty, "\(declaration.issues())")
        let expectedTitles: [DisplayText] = [
            .localized("stat3.preset.local_ai.tokens"),
            .localized("stat3.preset.local_ai.requests"),
            .localized("stat3.preset.local_ai.duration"),
        ]
        XCTAssertEqual(Set(declaration.metrics.map(\.name.rawValue)), ["ai.tokens.per.second", "ai.requests.active", "ai.request.duration"])
        XCTAssertEqual(Set(declaration.metrics.map(\.semantics)), [.rate, .count, .duration])
        XCTAssertEqual(declaration.charts.map(\.surface), [.popup, .popup, .popup])
        XCTAssertEqual(declaration.metrics.map(\.displayTitle), expectedTitles)
        XCTAssertEqual(declaration.charts.map(\.displayTitle), expectedTitles)
    }

    func testInstallingRegistersTheExpectedCards() throws {
        let declaration = try LocalAIPreset.declaration()
        let (configuration, installed) = DeclaredChartInstaller.install([declaration], into: Configuration(layouts: []))

        XCTAssertEqual(installed.count, 3)
        let popup = try XCTUnwrap(configuration.layout(for: .popup))
        XCTAssertEqual(popup.cards.count, 3)
        XCTAssertEqual(Set(popup.cards.compactMap(\.origin)), ["otlp|local-ai.tokens", "otlp|local-ai.requests", "otlp|local-ai.duration"])
        XCTAssertEqual(popup.cards.compactMap(\.primaryChart?.chart), [.sparkline, .value, .line])
        XCTAssertEqual(
            popup.cards.compactMap(\.primaryChart).flatMap(\.metrics).map(\.name.rawValue),
            ["ai.tokens.per.second", "ai.requests.active", "ai.request.duration"]
        )

        let second = DeclaredChartInstaller.install([declaration], into: configuration)
        XCTAssertTrue(second.installed.isEmpty)
        XCTAssertEqual(second.configuration.layout(for: .popup)?.cards.count, 3)
    }

    func testInstallingWritesTheFileAndDoesNotClobberAnEditedFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stat3-local-ai-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        XCTAssertEqual(try LocalAIPreset.install(in: directory), .installed)
        let url = directory.appendingPathComponent(LocalAIPreset.fileName)
        let written = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(written, LocalAIPreset.json)
        XCTAssertTrue(try LocalAIPreset.declaration().isInstallable)

        let edited = written.replacingOccurrences(of: "\"Local AI\"", with: "\"Edited local AI\"")
        try edited.write(to: url, atomically: true, encoding: .utf8)

        XCTAssertEqual(try LocalAIPreset.install(in: directory), .alreadyInstalled)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), edited)
    }
}
