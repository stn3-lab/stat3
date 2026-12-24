import AppKit
import XCTest
import Stat3Charts
import Stat3Model
import Stat3Sources
@testable import Stat3UI

/// The Diagnostics page is human-first: a scannable health overview, then technical details
/// behind a collapsed disclosure. The technical prose must be written for the locale rather than
/// leaking English description tokens into the Chinese page.
@MainActor
final class DiagnosticsTests: XCTestCase {
    private typealias U = UITestSupport
    private typealias H = SettingsTestHarness

    func testENAndZHHansKeepExactKeyParity() throws {
        let english = try XCTUnwrap(L10n.tables[.english]), chinese = try XCTUnwrap(L10n.tables[.simplifiedChinese])
        XCTAssertTrue(Set(english.keys) == Set(chinese.keys) && !english.isEmpty)
    }

    func testDiagnosticsOpensOnTheHealthOverviewNotTheMetricWall() throws {
        let h = try H(page: .diagnostics), shown = h.texts(includeButtons: true)
        for key: LocalizationKey in ["settings.diagnostics.health.local", "settings.otlpEnabled", "settings.diagnostics.history",
                                     "settings.diagnostics.declarations.folder", "settings.diagnostics.health.retention"] {
            h.assertKey(key, includeButtons: true, "the overview states \(key.rawValue)")
        }
        for metric in BuiltinMetrics.all { XCTAssertFalse(shown.contains { $0.contains(metric.name.rawValue) }, "collapsed page must not open on \(metric.name.rawValue)") }
    }

    func testZHHansDiagnosticsLocalizesDescriptionsAndDimensions() throws {
        try U.withLanguage(.simplifiedChinese) {
            let h = try H(page: .diagnostics) { $0.update(snapshot: U.snapshot([U.series(BuiltinMetrics.cpuUtilization, 0.42)]), layout: nil) }
            try h.click("settings.diagnostics.provenance")
            let body = h.joinedTexts(includeButtons: true)
            for key: LocalizationKey in [
                "settings.diagnostics.dimension.core", "settings.diagnostics.dimension.direction", "settings.diagnostics.dimension.volume",
                "settings.diagnostics.dimension.interface", "settings.diagnostics.dimension.sensor", "settings.diagnostics.dimension.fan",
                "settings.diagnostics.dimension.component", "settings.diagnostics.source.hostProcessorInfo", "settings.diagnostics.source.ioReportGPU",
                "settings.diagnostics.source.networkTable", "settings.diagnostics.source.energy",
            ] { XCTAssertTrue(body.contains(L10n.shared.text(key)), "missing localized \(key.rawValue)") }
            for leak in [
                "Instantaneous value", "Running total", "Cumulative", "Per interval", "Whole numbers", "Automatic",
                "host_processor_info", "IOReport GPU stats + device tree", "IOReport Energy Model", "sysctl NET_RT_IFLIST2", "local collector",
            ] { XCTAssertFalse(body.contains(leak), "English diagnostics leak: \(leak)") }
        }
    }

    /// A live tick updates the health rows in place; an expanded disclosure and the focused OTLP switch must survive it.
    func testALiveRefreshKeepsTheExpandedDetailsAndKeyboardFocus() throws {
        let h = try H(settings: U.settings { $0.otlpEnabled = true }, page: .diagnostics, orderFront: true)
        defer { h.close() }
        try h.click("settings.diagnostics.provenance")
        h.assertKey("settings.diagnostics.note")
        h.window.makeFirstResponder(try h.switchControl("settings.otlpEnabled"))

        h.tick(U.otlpSnapshot(received: 4))
        h.assertKey("settings.diagnostics.note", "the disclosure stayed expanded")
        h.assertText(L10n.shared.text("settings.diagnostics.source.ok", count: 4), "the live delivery fact refreshed in place")
        XCTAssertEqual((h.window.firstResponder as? NSSwitch)?.accessibilityLabel(), L10n.shared.text("settings.otlpEnabled"))
    }

    /// Local sampling counts only local identities; an OTLP series or unavailable metric must not inflate the local health line.
    func testLocalHealthCountsOnlyLocalMetrics() throws {
        let local = MetricIdentity(source: "local", resource: "local", name: BuiltinMetrics.cpuUtilization.name)
        let otlp = MetricIdentity(source: "otlp", resource: "remote", name: BuiltinMetrics.memoryUtilization.name)
        let h = try H(page: .diagnostics) {
            $0.update(snapshot: AppSnapshot(
                series: [U.series(name: local.name, 0.4, source: local.source, resource: local.resource), U.series(name: otlp.name, 0.6, source: otlp.source, resource: otlp.resource)],
                unavailable: [local: .noData, otlp: .sourceError("decoder rejected the sample")], hostResource: "local", generatedAt: U.referenceDate
            ), layout: nil)
        }
        h.assertText(String(format: L10n.shared.text("settings.diagnostics.health.ok"), 1, 1))
        h.assertText(String(format: L10n.shared.text("settings.diagnostics.health.ok"), 2, 2), present: false)
    }

    func testMetricProvenanceMatchesCollectorSourcesAndDescriptorDimensions() throws {
        try U.withLanguage(.english) {
            let byName = Dictionary(uniqueKeysWithValues: MetricProvenance.all().map { ($0.name, $0) })
            XCTAssertTrue(byName["system.gpu.frequency"]?.source == L10n.shared.text("settings.diagnostics.source.ioReportGPU")
                          && byName["system.gpu.frequency"]?.source != L10n.shared.text("settings.diagnostics.source.gpu")
                          && byName["system.gpu.utilization"]?.source == L10n.shared.text("settings.diagnostics.source.gpu"))
            for scalar in ["system.memory.pressure", "system.memory.swap.usage", "system.temperature.cpu", "system.temperature.gpu"] {
                XCTAssertTrue(try XCTUnwrap(byName[scalar]).dimensions.isEmpty, "\(scalar) is scalar and must not list dimensions")
            }
            for (metric, keys) in [
                ("system.disk.io.rate", ["settings.diagnostics.dimension.direction"]), ("system.network.io.rate", ["settings.diagnostics.dimension.direction"]),
                ("system.disk.volume.used", ["settings.diagnostics.dimension.volume"]),
                ("system.network.interface.io.rate", ["settings.diagnostics.dimension.interface", "settings.diagnostics.dimension.direction"]),
                ("system.memory.composition", ["settings.diagnostics.dimension.state"]), ("system.temperature", ["settings.diagnostics.dimension.sensor"]),
            ] as [(String, [LocalizationKey])] { XCTAssertEqual(byName[metric]?.dimensions, keys.map(L10n.shared.text)) }
        }
    }

    func testMetricProvenanceReportsSlowLaneCadenceMatchingLocalSystemSource() throws {
        try U.withLanguage(.english) {
            let byName = Dictionary(uniqueKeysWithValues: MetricProvenance.all().map { ($0.name, $0) })
            for metric in BuiltinMetrics.all {
                XCTAssertEqual(try XCTUnwrap(byName[metric.name.rawValue]).isSlow, metric.isSlow, metric.name.rawValue)
            }
            let fastNames = ["system.cpu.utilization", "system.memory.utilization"]
            let slowNames = ["system.gpu.utilization", "system.power.usage", "system.temperature.cpu", "system.disk.volume.used", "system.cpu.frequency"]
            for interval in SampleInterval.allCases {
                let expectedSlow = LocalSystemSource.slowInterval(fast: interval.seconds, watched: true)
                for name in fastNames {
                    let row = try XCTUnwrap(byName[name])
                    XCTAssertEqual(row.cadence(for: interval.seconds), interval.seconds)
                    XCTAssertTrue(row.summary(sampleInterval: interval.seconds).contains("every \(String(format: "%g", interval.seconds)) s"))
                }
                for name in slowNames {
                    let row = try XCTUnwrap(byName[name])
                    XCTAssertTrue(row.isSlow && row.cadence(for: interval.seconds) == expectedSlow && expectedSlow > interval.seconds)
                    XCTAssertTrue(row.summary(sampleInterval: interval.seconds).contains("every \(String(format: "%g", expectedSlow)) s"))
                }
            }
            let h = try H(page: .diagnostics, orderFront: true, fresh: true)
            defer { h.close() }
            try h.click("settings.diagnostics.provenance")
            for interval in [SampleInterval.medium, .slow] {
                if interval != .medium { h.sync { $0.sampleInterval = interval } }
                h.assertText(try XCTUnwrap(byName["system.cpu.utilization"]).summary(sampleInterval: interval.seconds))
                h.assertText(try XCTUnwrap(byName["system.gpu.utilization"]).summary(sampleInterval: interval.seconds))
            }
        }
    }

    func testDiagnosticsStructureRowsTrackDeclarationTitleKeyAndSampleInterval() throws {
        let h = try H(page: .diagnostics, orderFront: true, fresh: true)
        defer { h.close() }
        let pageView = try h.pageView()

        h.tick(AppSnapshot(declarations: [SourceDeclaration(source: "otlp", titleKey: "metric.cpu.title")]))
        let rowsBeforeKeyChange = pageView.diagnosticsStructureRows()
        h.assertKey("metric.cpu.title")

        h.tick(AppSnapshot(declarations: [SourceDeclaration(source: "otlp", titleKey: "metric.memory.title")]))
        XCTAssertNotEqual(pageView.diagnosticsStructureRows(), rowsBeforeKeyChange)
        h.assertKey("metric.memory.title")

        try h.click("settings.diagnostics.provenance")
        let rowsBeforeIntervalChange = pageView.diagnosticsStructureRows()
        let slowExpected = try XCTUnwrap(MetricProvenance.all().first).summary(sampleInterval: SampleInterval.slow.seconds)
        h.assertText(slowExpected, present: false)
        h.sync { $0.sampleInterval = .slow }
        XCTAssertNotEqual(pageView.diagnosticsStructureRows(), rowsBeforeIntervalChange)
        h.assertText(slowExpected)
    }
}

/// Local AI preset session installation, zh-Hans localization, and relaunch idempotency.
@MainActor
final class LocalAIPresetInstallationTests: XCTestCase {
    private typealias U = UITestSupport

    private func makeSession(prefix: String) throws -> (store: ConfigurationStore, session: ConfigurationSession) {
        let store = ConfigurationStore(directory: try U.tempDirectory(prefix: prefix, in: self))
        return (store, ConfigurationSession(files: store))
    }

    func testInstallingWritesReloadsAndIsIdempotent() throws {
        let (store, session) = try makeSession(prefix: "stat3-local-ai-session"), baseline = session.configuration.layout(for: .popup)?.cards.count ?? 0
        XCTAssertTrue(session.declarations.isEmpty && session.installLocalAIPreset() == .installed
                      && session.declarations.map(\.title) == ["Local AI"] && session.configuration.layout(for: .popup)?.cards.count == baseline + 3)

        let url = store.declarationsDirectory.appendingPathComponent(LocalAIPreset.fileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let edited = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "\"Local AI\"", with: "\"My local AI\"")
        try edited.write(to: url, atomically: true, encoding: .utf8)

        XCTAssertTrue(try session.installLocalAIPreset() == .alreadyInstalled && session.declarations.map(\.title) == ["My local AI"]
                      && String(contentsOf: url, encoding: .utf8) == edited && session.configuration.layout(for: .popup)?.cards.count == baseline + 3)
    }

    func testTheInstalledPresetTitlesRenderInChinese() throws {
        try U.withLanguage(.simplifiedChinese) {
            let declaration = try LocalAIPreset.declaration(), expectedTitles = ["\u{4EE4}\u{724C}\u{541E}\u{5410}\u{91CF}", "\u{6D3B}\u{8DC3}\u{8BF7}\u{6C42}", "\u{8BF7}\u{6C42}\u{8017}\u{65F6}"]
            XCTAssertTrue(L10n.shared.text(try XCTUnwrap(declaration.displayTitle)) == "\u{672C}\u{5730} AI"
                          && declaration.metrics.map { L10n.shared.text($0.display.title) } == expectedTitles)

            let (configuration, _) = DeclaredChartInstaller.install([declaration], into: Configuration(layouts: []))
            let cardTitles = try XCTUnwrap(configuration.layout(for: .popup)).cards.compactMap { $0.primaryChart?.title ?? $0.title }.map(L10n.shared.text)
            let otlp = try XCTUnwrap(MetricCatalog.sections(in: AppSnapshot(declarations: [declaration])).first { $0.source == "otlp" })
            XCTAssertTrue(cardTitles == expectedTitles && !cardTitles.contains("Token throughput") && Set(otlp.entries.map { L10n.shared.text($0.title) }) == Set(cardTitles))

            let h = try SettingsTestHarness(page: .diagnostics) {
                $0.declarationsDirectory = URL(fileURLWithPath: "/tmp/stat3-declarations")
                $0.update(snapshot: AppSnapshot(declarations: [declaration]), layout: nil)
            }
            h.assertText("\u{672C}\u{5730} AI")
            h.assertText("Local AI", present: false)
        }
    }

    func testARelaunchReadsTheInstalledPresetOnce() throws {
        let (store, first) = try makeSession(prefix: "stat3-local-ai-relaunch"), baseline = first.configuration.layout(for: .popup)?.cards.count ?? 0
        XCTAssertTrue(first.installLocalAIPreset() == .installed && first.configuration.layout(for: .popup)?.cards.count == baseline + 3)
        let reopened = ConfigurationSession(files: store)
        XCTAssertTrue(reopened.declarations.map(\.title) == ["Local AI"] && reopened.configuration.layout(for: .popup)?.cards.count == baseline + 3)
    }
}

/// Diagnostics page Local AI preset button wiring through `AppController`.
@MainActor
final class LocalAIPresetButtonTests: XCTestCase {
    private typealias U = UITestSupport

    func testInstallThenReloadGoesThroughTheRealButtonAndKeepsTheFile() throws {
        U.ensureApplication()
        try U.withSettingsApp(prefix: "stat3-preset-button", page: .diagnostics, start: false, configure: { $0.language = .english }, in: self) { controller, files, page in
            U.layout(page, width: 640)
            let install = try XCTUnwrap(U.buttonTitled("settings.diagnostics.preset.install", in: page))
            XCTAssertTrue(install.isEnabled)
            install.performClick(nil)

            let url = files.declarationsDirectory.appendingPathComponent(LocalAIPreset.fileName)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            let afterInstall = try String(contentsOf: url, encoding: .utf8)
            let reload = try XCTUnwrap(U.buttonTitled("settings.diagnostics.preset.reload", in: try XCTUnwrap(controller.settingsPageView)))
            XCTAssertTrue(reload.isEnabled)
            reload.performClick(nil)

            let texts = U.texts(in: try XCTUnwrap(controller.settingsPageView))
            XCTAssertTrue(try String(contentsOf: url, encoding: .utf8) == afterInstall
                          && texts.contains(L10n.shared.text("settings.diagnostics.preset.unchanged"))
                          && !texts.contains(L10n.shared.text("settings.diagnostics.preset.rejected", "")))
        }
    }

    func testARejectedPresetFileShowsRejectedAndStillOffersReload() throws {
        U.ensureApplication()
        let files = ConfigurationStore(directory: try U.tempDirectory(prefix: "stat3-preset-rejected", in: self))
        try files.saveSettings(U.settings { $0.language = .english })
        try FileManager.default.createDirectory(at: files.declarationsDirectory, withIntermediateDirectories: true)
        try "{not a declaration".write(to: files.declarationsDirectory.appendingPathComponent(LocalAIPreset.fileName), atomically: true, encoding: .utf8)
        let controller = AppController(files: files, machine: .appleSilicon)
        defer { controller.stop() }
        controller.showSettings(page: .diagnostics)
        let page = try XCTUnwrap(controller.settingsPageView)
        U.layout(page, width: 640)
        let body = U.texts(in: page)
        XCTAssertTrue(try XCTUnwrap(U.buttonTitled("settings.diagnostics.preset.reload", in: page)).isEnabled
                      && body.contains { $0.hasPrefix(L10n.shared.text("settings.diagnostics.preset.rejected", "")) }
                      && !body.contains(L10n.shared.text("settings.diagnostics.preset.installed")))
    }
}
