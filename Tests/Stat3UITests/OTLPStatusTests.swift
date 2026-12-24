import AppKit
import Foundation
import XCTest
import Stat3Charts
import Stat3Model
@testable import Stat3Sources
@testable import Stat3UI

/// The diagnostics row is the only place a user learns whether the loopback receiver is really
/// accepting connections. These checks pin the no-fake-values rule at that row: a listener that
/// has not reached `.ready` never reads as "Listening".
@MainActor
final class OTLPStatusTests: XCTestCase {
    private typealias U = UITestSupport
    private typealias H = SettingsTestHarness

    private func diagnosticsHarness(port: UInt16 = UserSettings.defaultOTLPPort, trackChanges: Bool = false) throws -> H {
        let h = try H(settings: U.settings { ($0.otlpEnabled, $0.otlpPort) = (true, port) },
                      page: .diagnostics, orderFront: true, trackChanges: trackChanges)
        addTeardownBlock { MainActor.assumeIsolated { h.close() } }
        return h
    }

    private func makeAppController(prefix: String) throws -> AppController {
        U.ensureApplication()
        let (controller, _) = try U.appController(prefix: prefix, in: self)
        addTeardownBlock { MainActor.assumeIsolated { controller.stop() } }
        return controller
    }

    func testAnEnabledReceiverWithoutAReadyListenerSaysItIsStarting() throws {
        let h = try diagnosticsHarness()
        h.tick(AppSnapshot(otlpListener: .starting))
        h.assertText(L10n.shared.text("settings.otlp.status.starting", 4318), "an enabled receiver that has not reached ready says it is starting")
        h.assertText(L10n.shared.text("settings.otlp.status.listening", 4318), present: false, "the row must not claim to listen before .ready")
    }

    func testAReadyListenerNamesThePortItActuallyBound() throws {
        let h = try diagnosticsHarness()
        h.tick(AppSnapshot(otlpListener: .listening(port: 43_118)))
        h.assertText(L10n.shared.text("settings.otlp.status.listening", 43_118), "a ready listener names the port the kernel gave it")
    }

    func testAFailedListenerShowsTheLocalizedReasonInsteadOfListening() throws {
        for language in [AppLanguage.english, .simplifiedChinese] {
            try U.withLanguage(language) {
                let h = try diagnosticsHarness()
                h.tick(AppSnapshot(otlpListener: .failed(.addressInUse)))
                let expectedIssue = L10n.shared.text("settings.otlp.issue.addressInUse")
                h.assertText(L10n.shared.text("settings.otlp.status.failed", expectedIssue), "the localized failure reason is shown for \(language)")
                h.assertText(L10n.shared.text("settings.otlp.status.listening", 4318), present: false, "a failed bind is never presented as a listener")
                h.assertText(L10n.shared.text("settings.otlp.status.starting", 4318), present: false, "the row is not still starting after a terminal failure")
            }
        }
    }

    func testAWaitingListenerShowsAWaitingStateNotATerminalFailure() throws {
        let h = try diagnosticsHarness()
        h.tick(AppSnapshot(otlpListener: .waiting(.networkDown)))
        let expectedIssue = L10n.shared.text("settings.otlp.issue.networkDown")
        h.assertText(L10n.shared.text("settings.otlp.status.waiting", 4318, expectedIssue), "waiting has its own honest localized message")
        h.assertText(L10n.shared.text("settings.otlp.status.listening", 4318), present: false, "waiting is not listening")
        h.assertText(L10n.shared.text("settings.otlp.status.failed", expectedIssue), present: false, "waiting is not a terminal failure")

        h.tick(AppSnapshot(otlpListener: .waiting(.other("Custom wait detail"))))
        h.assertText(L10n.shared.text("settings.otlp.status.waiting", 4318, "Custom wait detail"))
    }

    /// Restarting the coordinator must not leave the previous listener payload on screen.
    func testTurningOTLPOffAndOnPublishesTheFreshListenerState() async throws {
        let controller = try makeAppController(prefix: "stat3-otlp-restart")

        controller.updateSettings(U.settings { $0.otlpEnabled = true })
        XCTAssertEqual(controller.snapshot.otlpListener, .starting)

        controller.updateSettings(U.settings { $0.otlpEnabled = false })
        XCTAssertEqual(controller.snapshot.otlpListener, .stopped)

        await controller.waitForPendingRestart()
        XCTAssertEqual(controller.snapshot.otlpListener, .stopped)
    }

    func testChangingOTLPAndSampleIntervalTogetherTriggersOneCoalescedRestart() async throws {
        let controller = try makeAppController(prefix: "stat3-coalesced-restart")

        let alternate = try XCTUnwrap(SampleInterval.allCases.first { $0 != UserSettings.factory.sampleInterval })
        controller.updateSettings(U.settings { ($0.otlpEnabled, $0.sampleInterval) = (true, alternate) })
        XCTAssertEqual(controller.coordinatorRestartCount, 1, "changing both otlpEnabled and sampleInterval in one update must schedule one restart")

        controller.updateSettings(.factory)
        await controller.waitForPendingRestart()
        XCTAssertEqual(controller.coordinatorRestartCount, 2)
        XCTAssertEqual(controller.coordinatorStartCount, 1, "overlapping restarts must cancel the superseded start and serialize cleanly")
        XCTAssertEqual(controller.snapshot.otlpListener, .stopped)
    }

    func testChangingThemeAndChartStyleTriggersSingleRepaintPass() throws {
        let savedCallbacks = (DS.onThemeChange, DS.onChartStyleChange)
        defer { (DS.onThemeChange, DS.onChartStyleChange) = savedCallbacks }
        try U.withVisualDefaults {
            let controller = try makeAppController(prefix: "stat3-theme-repaint")
            controller.start()

            let nextTheme = try XCTUnwrap(ColorTheme.allCases.first { $0 != UserSettings.factory.theme })
            let nextStyle = try XCTUnwrap(ChartStyle.allCases.first { $0 != UserSettings.factory.chartStyle })
            let updatesBefore = controller.surfaces.statusItemUpdateCount, themeAppliesBefore = controller.surfaces.themeApplyCount

            controller.updateSettings(U.settings { ($0.theme, $0.chartStyle) = (nextTheme, nextStyle) })
            XCTAssertEqual(DS.theme, nextTheme)
            XCTAssertEqual(DS.chartStyle, nextStyle)
            XCTAssertEqual(controller.surfaces.statusItemUpdateCount - updatesBefore, 1, "changing theme and chartStyle together must repaint surfaces in a single pass")
            XCTAssertEqual(controller.surfaces.themeApplyCount - themeAppliesBefore, 1, "theme application must run once instead of firing per global property mutation")
        }
    }

    func testAnEnabledReceiverWhoseListenerStoppedSaysSo() throws {
        let h = try diagnosticsHarness()
        h.tick(AppSnapshot(otlpListener: .stopped))
        h.assertKey("settings.otlp.status.stopped", "a stopped receiver is not drawn as a live listener")
    }

    func testChangingOTLPPortRestartsOnlyWhenEnabledAndBindsConfiguredLoopbackPort() async throws {
        let controller = try makeAppController(prefix: "stat3-otlp-port")

        let (portA, portB): (UInt16, UInt16) = (43_818, 43_819)
        controller.updateSettings(U.settings { $0.otlpPort = portA })
        XCTAssertEqual(controller.coordinatorRestartCount, 0, "changing otlpPort while OTLP is disabled must not restart the coordinator")

        for (index, port) in [(1, portA), (2, portB)] {
            controller.updateSettings(U.settings { ($0.otlpEnabled, $0.otlpPort) = (true, port) })
            await controller.waitForPendingRestart()
            XCTAssertEqual(controller.coordinatorRestartCount, index)
            await assertEventually("OTLPReceiver must bind the configured loopback port \(port)") {
                controller.snapshot.otlpListener == .listening(port: port)
            }
        }
    }

    func testEnablingOTLPWhileCollectionIsPausedTransitionsToListeningImmediately() async throws {
        let controller = try makeAppController(prefix: "stat3-otlp-paused")

        let port: UInt16 = 43_820
        controller.updateSettings(U.settings { ($0.collectionPaused, $0.otlpEnabled, $0.otlpPort) = (true, true, port) })
        await controller.waitForPendingRestart()
        await assertEventually("OTLP listener must transition from .starting to .listening even while paused") {
            controller.snapshot.otlpListener == .listening(port: port)
        }
    }

    func testDiagnosticsPortFieldClampsInvalidInputAndUpdatesStatusPort() throws {
        let h = try diagnosticsHarness(port: 14_318, trackChanges: true)
        h.tick(AppSnapshot(otlpListener: .starting))
        h.assertText(L10n.shared.text("settings.otlp.status.starting", 14_318), "starting status should display the configured loopback port")

        XCTAssertEqual(try h.textField(id: "settings.otlp.port").stringValue, "14318")
        for (input, expected) in [("80", UInt16(1_024)), ("99999", 65_535)] {
            let field = try h.textField(id: "settings.otlp.port")
            field.stringValue = input
            U.trigger(field)
            XCTAssertEqual(h.written?.otlpPort, expected)
            XCTAssertEqual(try h.textField(id: "settings.otlp.port").stringValue, String(expected))
        }

        let field = try h.textField(id: "settings.otlp.port"), writesBefore = h.writeCount
        field.stringValue = "not-a-number"
        U.trigger(field)
        XCTAssertEqual(h.writeCount, writesBefore, "unparseable input must revert without committing")
        XCTAssertEqual(field.stringValue, "65535")
    }
}

/// The quick-connect section is static text plus two pasteboard buttons. It never runs a process
/// and never shows an alert: the confirmation is a line of text on the page itself.
@MainActor
final class LocalOTLPGuideTests: XCTestCase {
    private typealias U = UITestSupport

    func testTheGuideSnippetsStayOnLoopbackAndEmitAPresetMetric() {
        let now = Date(timeIntervalSince1970: 1_700_000_123)
        let payload = LocalOTLPGuide.payload(now: now), command = LocalOTLPGuide.testCommand(now: now)
        let env = LocalOTLPGuide.environment()
        XCTAssertEqual(LocalOTLPGuide.endpoint(), "http://127.0.0.1:4318/v1/metrics")
        XCTAssertFalse(LocalOTLPGuide.endpoint().contains("0.0.0.0"))
        for needle in ["127.0.0.1:4318/v1/metrics", "OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf"] { XCTAssertTrue(env.contains(needle)) }
        XCTAssertFalse(env.contains("OTEL_EXPORTER_OTLP_PROTOCOL=http/json"))
        for needle in ["Content-Type: application/json", payload, "--fail-with-body"] { XCTAssertTrue(command.contains(needle)) }
        for needle in ["\"resourceMetrics\"", "\"scopeMetrics\"", "\"gauge\"", "\"dataPoints\"", "\"asDouble\":3", LocalAIPreset.smokeMetric.rawValue, "1700000123000000000"] {
            XCTAssertTrue(payload.contains(needle))
        }
    }

    func testTheGuideUsesConfiguredLoopbackPortInURLsEnvironmentAndCopiedSnippets() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_123), customPort: UInt16 = 14_318, env = LocalOTLPGuide.environment(port: customPort)
        XCTAssertTrue(LocalOTLPGuide.endpoint(port: customPort) == "http://127.0.0.1:14318/v1/metrics"
                      && env.contains("OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:14318")
                      && env.contains("OTEL_EXPORTER_OTLP_METRICS_ENDPOINT=http://127.0.0.1:14318/v1/metrics")
                      && LocalOTLPGuide.testCommand(port: customPort, now: now).contains("http://127.0.0.1:14318/v1/metrics"))

        let pasteboard = makePasteboard(prefix: "stat3.local-otlp-port")
        let (_, content) = try expandedGuide(settings: U.settings { $0.otlpPort = customPort }) { $0.pasteboard = pasteboard }
        let rendered = U.texts(in: content, includeButtons: false)
        XCTAssertTrue(rendered.contains("http://127.0.0.1:14318/v1/metrics") && rendered.contains { $0.contains("OTEL_EXPORTER_OTLP_ENDPOINT=http://127.0.0.1:14318") })

        try XCTUnwrap(U.buttonTitled("settings.diagnostics.otlp.copyEnvironment", in: content)).performClick(nil)
        XCTAssertEqual(pasteboard.string(forType: .string), env)
    }

    func testTheCopyButtonsWriteTheExactSnippetsAndConfirmInline() throws {
        let pasteboard = makePasteboard(prefix: "stat3.local-otlp"), (controller, content) = try expandedGuide { $0.pasteboard = pasteboard }
        let commandLabel = try XCTUnwrap(U.controls(of: NSTextField.self, in: content).first { $0.stringValue.hasPrefix("curl --fail-with-body") })
        XCTAssertLessThanOrEqual(commandLabel.frame.maxX, try XCTUnwrap(controller.pageView).bounds.width, "the guide wraps inside the 640pt page instead of using a fixed width")

        for (key, expected) in [("settings.diagnostics.otlp.copyEnvironment" as LocalizationKey, { LocalOTLPGuide.environment() }),
                                ("settings.diagnostics.otlp.copyCommand", { controller.pageView?.otlpGuideCommand ?? "" })] {
            try XCTUnwrap(U.buttonTitled(key, in: content)).performClick(nil)
            XCTAssertTrue(pasteboard.string(forType: .string) == expected() && U.texts(in: content).contains(L10n.shared.text("settings.diagnostics.otlp.copied")) && controller.window?.attachedSheet == nil)
        }
    }

    func testCopyCommandGeneratesAFreshTimestampAtClickTime() throws {
        let pasteboard = makePasteboard(prefix: "stat3.local-otlp-fresh"), (controller, content) = try expandedGuide { $0.pasteboard = pasteboard }
        let staleDate = Date(timeIntervalSince1970: 1_700_000_000), staleNanos = Int64(1_700_000_000_000_000_000)
        controller.pageView?.otlpGuideCommand = LocalOTLPGuide.testCommand(now: staleDate)

        let button = try XCTUnwrap(U.buttonTitled("settings.diagnostics.otlp.copyCommand", in: content))
        button.performClick(nil)
        let firstCopied = try XCTUnwrap(pasteboard.string(forType: .string)), firstNanos = try XCTUnwrap(Self.timeUnixNano(in: firstCopied))
        XCTAssertTrue(firstNanos > staleNanos && firstCopied == controller.pageView?.otlpGuideCommand)

        Thread.sleep(forTimeInterval: 0.002)
        button.performClick(nil)
        XCTAssertGreaterThan(try XCTUnwrap(Self.timeUnixNano(in: try XCTUnwrap(pasteboard.string(forType: .string)))), firstNanos, "subsequent clicks must mint a newer timeUnixNano")
    }

    func testAFailedPasteboardWriteUsesInlineFailureText() throws {
        let (controller, content) = try expandedGuide { $0.copyText = { _, _ in false } }
        U.buttonTitled("settings.diagnostics.otlp.copyCommand", in: content)?.performClick(nil)
        XCTAssertTrue(U.texts(in: content).contains(L10n.shared.text("settings.diagnostics.otlp.copyFailed")))
        XCTAssertFalse(U.texts(in: content).contains(L10n.shared.text("settings.diagnostics.otlp.copied")))
        XCTAssertNil(controller.window?.attachedSheet)
    }

    func testTheNewDiagnosticsKeysExistInBothLanguages() throws {
        let english = try XCTUnwrap(L10n.tables[.english]), chinese = try XCTUnwrap(L10n.tables[.simplifiedChinese])
        XCTAssertEqual(Set(english.keys), Set(chinese.keys))
        for key: LocalizationKey in [
            "settings.diagnostics.otlp.guide", "settings.diagnostics.otlp.endpoint", "settings.diagnostics.otlp.environment",
            "settings.diagnostics.otlp.command", "settings.diagnostics.otlp.copyEnvironment", "settings.diagnostics.otlp.copyCommand",
            "settings.diagnostics.otlp.copied", "settings.diagnostics.otlp.copyFailed", "settings.diagnostics.preset.title",
            "settings.diagnostics.preset.detail", "settings.diagnostics.preset.install", "settings.diagnostics.preset.installed",
            "settings.diagnostics.preset.added", "settings.diagnostics.preset.unchanged", "settings.diagnostics.preset.failed",
            "settings.diagnostics.preset.reload", "settings.diagnostics.preset.pending", "settings.diagnostics.preset.rejected",
        ] {
            XCTAssertNotNil(english[key.rawValue], "en is missing \(key.rawValue)")
            XCTAssertNotNil(chinese[key.rawValue], "zh-Hans is missing \(key.rawValue)")
        }
    }

    func testPayloadClampsDistantAndNonFiniteDatesWithoutOverflow() throws {
        for (date, expected) in [
            (Date.distantFuture, Int64(9_223_372_036_000_000_000)), (.distantPast, 0),
            (Date(timeIntervalSince1970: .infinity), 9_223_372_036_000_000_000),
            (Date(timeIntervalSince1970: -.infinity), 0), (Date(timeIntervalSince1970: .nan), 0),
        ] {
            XCTAssertEqual(try XCTUnwrap(Self.timeUnixNano(in: LocalOTLPGuide.payload(now: date))), expected)
        }
    }

    private func makePasteboard(prefix: String) -> NSPasteboard {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("\(prefix).\(UUID().uuidString)"))
        addTeardownBlock { MainActor.assumeIsolated { _ = pasteboard.clearContents() } }
        return pasteboard
    }

    private func expandedGuide(
        settings: UserSettings = .factory, configure: (SettingsWindowController) -> Void
    ) throws -> (controller: SettingsWindowController, content: NSView) {
        let (controller, content) = try U.settingsWindow(settings: settings, page: .diagnostics, height: 720) {
            $0.declarationsDirectory = URL(fileURLWithPath: "/tmp/stat3-declarations")
            configure($0)
        }
        try XCTUnwrap(U.buttonTitled("settings.diagnostics.otlp.guide", in: content)).performClick(nil)
        content.layoutSubtreeIfNeeded()
        return (controller, content)
    }

    private static func timeUnixNano(in command: String) -> Int64? {
        guard let match = command.firstMatch(of: #/"timeUnixNano":"(\d+)"/#) else { return nil }
        return Int64(match.1)
    }
}

/// The copied smoke command must do more than look plausible: the exact payload is decoded by the
/// real OTLP JSON decoder and posted to a live loopback receiver, where it delivers a real sample
/// for a metric declared by the Local AI preset.
final class LocalOTLPSmokeTests: XCTestCase {
    func testTheExactPayloadDeliversAPresetReadingThroughDecoderAndReceiver() async throws {
        let now = Date(), payload = LocalOTLPGuide.payload(now: now), declaration = try LocalAIPreset.declaration()
        let presetNames = Set(declaration.metrics.map(\.name))

        let decoded = try OTLPMetricsDecoder.decode(Data(payload.utf8), now: now)
        let decodedSample = try XCTUnwrap(decoded.samples.first)
        XCTAssertEqual(decoded.samples.count, 1)
        XCTAssertTrue(presetNames.contains(decodedSample.series.metric.name))
        XCTAssertEqual(decodedSample.series.metric.name, LocalAIPreset.smokeMetric)
        XCTAssertEqual(decodedSample.value, .scalar(3))
        XCTAssertEqual(decodedSample.timestamp.timeIntervalSince1970, now.timeIntervalSince1970, accuracy: 0.001)

        let command = LocalOTLPGuide.testCommand(now: now)
        XCTAssertTrue(command.contains(payload) && command.contains("--fail-with-body"))

        let receiver = OTLPReceiver(port: UInt16.random(in: 20_000...45_000))
        do { try await receiver.start() } catch { throw XCTSkip("loopback port unavailable: \(error)") }
        let port: UInt16
        do {
            port = try await receiver.waitUntilReady()
        } catch {
            await receiver.stop()
            throw XCTSkip("loopback listener unavailable: \(error)")
        }
        defer { Task { await receiver.stop() } }

        let batchTask = Task { await receiver.batches.first { _ in true } }
        let (body, response) = try await send(port: port, payload: payload)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "{}")
        let received = await batchTask.value
        let batch = try XCTUnwrap(received)
        let delivered = try XCTUnwrap(batch.samples.first { presetNames.contains($0.series.metric.name) })
        XCTAssertEqual(delivered.series.metric.name, LocalAIPreset.smokeMetric)
        XCTAssertEqual(delivered.value, .scalar(3))
        XCTAssertFalse(batch.samples.isEmpty)
    }

    private func send(port: UInt16, payload: String) async throws -> (Data, URLResponse) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/metrics")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(payload.utf8)
        return try await URLSession.shared.data(for: request)
    }
}
