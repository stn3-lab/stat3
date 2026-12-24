import AppKit
import XCTest
import Stat3Charts
import Stat3Model
import Stat3Sources
@testable import Stat3UI

/// The sampler hands the settings window a snapshot about twice a second. These checks pin the
/// difference between a value that changed and a page whose rows changed: the first updates in
/// place, the second rebuilds.
@MainActor
final class SettingsLiveUpdateTests: XCTestCase {
    private typealias U = UITestSupport
    private typealias H = SettingsTestHarness

    func testALiveSnapshotTickRefreshesDiagnosticsWithoutReplacingItsControls() throws {
        let h = try H(settings: U.settings { $0.otlpEnabled = true }, page: .diagnostics, orderFront: true)
        defer { h.close() }
        let firstToggle = try h.switchControl("settings.otlpEnabled")
        h.assertText(L10n.shared.text("settings.otlp.status.starting", 4318))

        // Adding a source-health row is structural; updating its count updates in place.
        h.tick(U.otlpSnapshot(received: 7))
        let secondToggle = try h.switchControl("settings.otlpEnabled")
        XCTAssertFalse(secondToggle === firstToggle)
        h.assertText(L10n.shared.text("settings.diagnostics.source.ok", count: 7))

        h.tick(U.otlpSnapshot(received: 9))
        XCTAssertIdentical(try h.switchControl("settings.otlpEnabled"), secondToggle)
        h.assertText(L10n.shared.text("settings.diagnostics.source.ok", count: 9))
        h.assertText(L10n.shared.text("settings.diagnostics.source.ok", count: 7), present: false)
    }

    func testALiveSnapshotTickKeepsTheScrollPositionAndControlInstances() throws {
        let h = try H(module: .network, orderFront: true)
        defer { h.close() }
        let scroll = try XCTUnwrap(U.firstScrollView(in: h.content)), document = try XCTUnwrap(scroll.documentView)
        let scrolled = min(120, document.frame.height - scroll.contentView.bounds.height), toggle = try XCTUnwrap(U.switches(in: h.content).first)
        XCTAssertGreaterThan(scrolled, 0)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: scrolled))
        h.tick()
        XCTAssertEqual(scroll.contentView.bounds.origin.y, scrolled, accuracy: 0.5)
        XCTAssertIdentical(try XCTUnwrap(U.switches(in: h.content).first), toggle)
    }

    func testLayoutTicksUpdateOverviewInPlaceAndRebuildMenuBar() throws {
        let overview = try H(page: .overview, orderFront: true)
        defer { overview.close() }
        let card = try XCTUnwrap(U.views(of: SettingsOverviewCard.self, in: overview.content).first)
        overview.tick(layout: U.menuBarLayout((0..<3).map { _ in U.card(BuiltinMetrics.cpuUtilization) }))
        XCTAssertTrue(U.views(of: SettingsOverviewCard.self, in: overview.content).first === card && U.texts(in: card).contains { $0.hasPrefix("3 ") })

        let cpu = U.card(BuiltinMetrics.cpuUtilization), memory = U.card(BuiltinMetrics.memoryUtilization)
        let menuBar = try H(page: .menuBar, orderFront: true) { $0.update(snapshot: .empty, layout: U.menuBarLayout([cpu])) }
        defer { menuBar.close() }
        let firstSwitch = try XCTUnwrap(U.switches(in: menuBar.content).first)
        XCTAssertEqual(U.views(of: SurfaceSlotRow.self, in: menuBar.content).count, 1)

        menuBar.tick(layout: U.menuBarLayout([cpu, memory]))
        XCTAssertTrue(U.views(of: SurfaceSlotRow.self, in: menuBar.content).count == 2 && U.switches(in: menuBar.content).first !== firstSwitch)
        menuBar.assertText(L10n.shared.text(BuiltinMetrics.display(for: memory.primaryChart!.metrics[0].name)!.title))
    }

    func testTogglingTheProvenanceDisclosureHidesItsNotesOnTheSamePage() throws {
        let h = try H(page: .diagnostics)
        h.assertKey("settings.diagnostics.note", present: false)
        try h.click("settings.diagnostics.provenance")
        h.assertKey("settings.diagnostics.note")
        try h.click("settings.diagnostics.provenance")
        h.assertKey("settings.diagnostics.note", present: false)
    }

    func testGeneralRefreshesLaunchAtLoginAndBackupStatusInPlaceAndRelocalizes() throws {
        try U.withVisualDefaults(language: .english) {
            let loginItem = U.FakeLoginItemService()
            let h = try H(page: .general, orderFront: true, fresh: true) { $0.loginItemService = loginItem }
            defer { h.close() }

            let toggle = try h.switchControl("settings.row.launchAtLogin"), export = try h.button("settings.configuration.export")
            XCTAssertEqual(toggle.state, .off)
            loginItem.isEnabled = true
            h.tick()
            try h.assertSwitch("settings.row.launchAtLogin", .on, sameAs: toggle)

            let englishStatus = L10n.shared.text("settings.configuration.exported")
            h.assertText(englishStatus, present: false)
            h.controller.setBackupStatus("settings.configuration.exported")
            h.content.layoutSubtreeIfNeeded()
            h.assertText(englishStatus)
            XCTAssertIdentical(export, try h.button("settings.configuration.export"))

            for language in [AppLanguage.simplifiedChinese, .english] {
                L10n.shared.language = language
                let localized = L10n.shared.text("settings.configuration.exported")
                h.sync { $0.language = language }
                _ = try h.layout()
                h.assertText(localized)
                if language == .simplifiedChinese { h.assertText(englishStatus, present: false) }
            }
        }
    }

    func testLocalAIPresetStatusChangeRefreshesDiagnosticsLive() throws {
        let directory = try U.tempDirectory(prefix: "stat3-preset-status-live", in: self)
        XCTAssertEqual(try LocalAIPreset.install(in: directory), .installed)
        let snapshot = AppSnapshot(declarations: [try LocalAIPreset.declaration()])
        let h = try H(page: .diagnostics, orderFront: true, fresh: true) {
            $0.declarationsDirectory = directory
            $0.update(snapshot: snapshot, layout: nil)
        }
        defer { h.close() }
        h.assertKey("settings.diagnostics.preset.installed")
        for (status, key) in [(LocalAIPresetStatus.alreadyInstalled, "settings.diagnostics.preset.unchanged"),
                              (.failed, "settings.diagnostics.preset.failed")] as [(LocalAIPresetStatus, LocalizationKey)] {
            h.controller.localAIPresetStatus = status
            h.tick(snapshot)
            h.assertKey(key)
        }
    }

    func testInactiveAndReopenedSettingsWindowsApplyLatestSnapshot() throws {
        let h = try H(settings: U.settings { $0.otlpEnabled = true }, page: .diagnostics, orderFront: true, fresh: true)
        defer { h.close() }
        h.window.resignKey()
        h.tick(U.otlpSnapshot(includeHealth: false))
        h.assertText(L10n.shared.text("settings.otlp.status.listening", 4318))

        h.window.close()
        XCTAssertNil(h.controller.pageView)
        h.controller.update(snapshot: U.otlpSnapshot(listener: .failed(.other("stale replay guard")), includeHealth: false), layout: nil)
        XCTAssertNil(h.controller.pageView)

        h.controller.showWindow(nil)
        _ = try h.layout()
        h.assertText(L10n.shared.text("settings.otlp.status.failed", "stale replay guard"))
        h.assertText(L10n.shared.text("settings.otlp.status.listening", 4318), present: false)
    }

    func testMenuBarLiveTickPreservesModePopupMenuItemsWhenChoicesAreUnchanged() throws {
        let layout = U.menuBarLayout([U.card(BuiltinMetrics.cpuUtilization)])
        let h = try H(page: .menuBar, orderFront: true) { $0.update(snapshot: .empty, layout: layout) }
        defer { h.close() }
        let popup = try XCTUnwrap(U.popups(in: try XCTUnwrap(U.views(of: SurfaceSlotRow.self, in: h.content).first)).first), originalItems = popup.itemArray
        XCTAssertFalse(originalItems.isEmpty)
        h.tick(U.snapshot([U.series(BuiltinMetrics.cpuUtilization, 0.55)]), layout: layout)
        XCTAssertTrue(popup.itemArray.count == originalItems.count && zip(originalItems, popup.itemArray).allSatisfy(===))
    }

    func testEdgeStripAndGeneralSyncControlsInPlaceOnExternalApply() throws {
        let h = try H(settings: U.settings { ($0.edgeStripEnabled, $0.edgeStripEdge, $0.edgeStripOffset, $0.autoHideInFullScreen) = (true, .right, 0.5, true) },
                      page: .edgeStrip, orderFront: true, fresh: true)
        defer { h.close() }
        let directionPopup = try h.popup("settings.edge.direction"), slider = try h.slider("settings.edge.offset")
        let autoHideSwitch = try h.switchControl("settings.edge.autoHideFullScreen"), stage = try XCTUnwrap(U.views(of: EdgePreviewView.self, in: h.content).first)
        try h.assertPopup("settings.edge.direction", selected: EdgeStripEdge.right)
        XCTAssertTrue(abs(slider.doubleValue - 0.5) < 0.0001 && autoHideSwitch.state == .on)
        h.assertText("50%")

        for (edge, offset, percentText, autoHide) in [(EdgeStripEdge.left, 0.25, "25%", false), (.top, 0.8, "80%", true)] {
            h.apply { ($0.edgeStripEdge, $0.edgeStripOffset, $0.autoHideInFullScreen) = (edge, offset, autoHide) }
            try h.assertPopup("settings.edge.direction", selected: edge, sameAs: directionPopup)
            try h.assertSwitch("settings.edge.autoHideFullScreen", autoHide ? .on : .off, sameAs: autoHideSwitch)
            XCTAssertTrue(try slider === h.slider("settings.edge.offset") && stage === U.views(of: EdgePreviewView.self, in: h.content).first
                          && abs(slider.doubleValue - offset) < 0.0001 && stage.edge == edge && abs(stage.offset - offset) < 0.0001)
            h.assertText(percentText)
            h.assertText("50%", present: false)
        }

        h.select(.general)
        let pauseSwitch = try h.switchControl("settings.row.pause")
        XCTAssertEqual(pauseSwitch.state, .off)
        for paused in [true, false] {
            h.apply { $0.collectionPaused = paused }
            try h.assertSwitch("settings.row.pause", paused ? .on : .off, sameAs: pauseSwitch)
        }
    }

    func testAutoSyncingControlsUpdateInPlaceAcrossSettingsPagesWithoutNotifyingOnChange() throws {
        try U.withVisualDefaults(theme: .aurora, chartStyle: .fineTicks) {
            let h = try H(page: .menuBar, orderFront: true, fresh: true, trackChanges: true)
            defer { h.close() }

            let (menuDisplay, spacing, monochrome) = (try h.switchControl("settings.display"), try h.popup("settings.spacing"), try h.switchControl("settings.row.monochromeMenuBar"))
            h.sync { ($0.menuBarItemVisible, $0.menuBarSpacing, $0.menuBarMonochrome) = (false, .compact, true) }
            try h.assertSwitch("settings.display", .off, sameAs: menuDisplay)
            try h.assertSwitch("settings.row.monochromeMenuBar", .on, sameAs: monochrome)
            try h.assertPopup("settings.spacing", selected: MenuBarSpacing.compact, sameAs: spacing)

            h.select(.popup)
            let (popupDisplay, navMode) = (try h.switchControl("settings.display"), try h.segmented("settings.popup.navigation"))
            let popupStage = try XCTUnwrap(U.views(of: PopupPreviewView.self, in: h.content).first)
            h.sync { ($0.popupEnabled, $0.popupNavigationMode) = (false, .singleWindow) }
            try h.assertSwitch("settings.display", .off, sameAs: popupDisplay)
            try h.assertSegmented("settings.popup.navigation", selected: PopupNavigationMode.singleWindow, sameAs: navMode)
            XCTAssertEqual(popupStage.mode, .singleWindow)

            h.select(.dock)
            let (dockDisplay, dockStyle, dockClick) = (try h.switchControl("settings.display"), try h.segmented("settings.dock.style"), try h.popup("settings.dock.click"))
            h.sync { ($0.dockTileEnabled, $0.dockIconStyle, $0.dockClickAction) = (true, .dual, .openSettings) }
            try h.assertSwitch("settings.display", .on, sameAs: dockDisplay)
            try h.assertSegmented("settings.dock.style", selected: DockIconStyle.dual, sameAs: dockStyle)
            try h.assertPopup("settings.dock.click", selected: DockClickAction.openSettings, sameAs: dockClick)

            h.select(.diagnostics)
            let otlp = try h.switchControl("settings.otlpEnabled")
            h.sync { $0.otlpEnabled = true }
            try h.assertSwitch("settings.otlpEnabled", .on, sameAs: otlp)

            h.select(.general)
            let (appearance, chartStyle, pause) = (try h.segmented("settings.appearanceMode"), try h.segmented("settings.chartStyle"), try h.switchControl("settings.row.pause"))
            let (temp, space, bandwidth, sample) = (try h.popup("settings.units.temperature"), try h.popup("settings.units.space"), try h.popup("settings.units.bandwidth"), try h.popup("settings.sample"))
            h.sync {
                ($0.appearance, $0.chartStyle, $0.temperatureUnit, $0.spaceUnit) = (.dark, .pixelMatrix, .fahrenheit, .gigabytes)
                ($0.bandwidthFormat, $0.sampleInterval, $0.collectionPaused) = (.megabits, .slow, true)
            }
            try h.assertSegmented("settings.appearanceMode", selected: AppearanceMode.dark, sameAs: appearance)
            try h.assertSegmented("settings.chartStyle", selected: ChartStyle.pixelMatrix, sameAs: chartStyle)
            try h.assertPopup("settings.units.temperature", selected: TemperatureUnit.fahrenheit, sameAs: temp)
            try h.assertPopup("settings.units.space", selected: SpaceUnit.gigabytes, sameAs: space)
            try h.assertPopup("settings.units.bandwidth", selected: BandwidthFormat.megabits, sameAs: bandwidth)
            try h.assertPopup("settings.sample", selected: SampleInterval.slow, sameAs: sample)
            try h.assertSwitch("settings.row.pause", .on, sameAs: pause)
            XCTAssertEqual(h.writeCount, 0)
        }
    }

    func testEdgeStripOffsetSliderDragUpdatesLivePreviewAndStripWithoutWritingDiskUntilMouseUp() throws {
        try U.withSettingsApp(prefix: "stat3-slider-drag", page: .edgeStrip, configure: {
            ($0.edgeStripEnabled, $0.edgeStripEdge, $0.edgeStripOffset) = (true, .right, 0.5)
        }, in: self) { app, files, edgePage in
            let slider = try XCTUnwrap(U.sliderLabeled("settings.edge.offset", in: edgePage))
            let stage = try XCTUnwrap(U.views(of: EdgePreviewView.self, in: edgePage).first)
            let strip = try XCTUnwrap(app.surfaces.edgeStripStorage)
            var currentEvent: NSEvent.EventType? = .leftMouseDown
            edgePage.currentEventType = { currentEvent }

            // Delete settings.json so any unexpected disk write during drag is caught immediately.
            try FileManager.default.removeItem(at: files.settingsURL)
            XCTAssertFalse(FileManager.default.fileExists(atPath: files.settingsURL.path))

            slider.doubleValue = 0.55
            U.trigger(slider)
            currentEvent = .leftMouseDragged
            for step in [0.60, 0.68, 0.75, 0.80] {
                slider.doubleValue = step
                U.trigger(slider)
                XCTAssertFalse(FileManager.default.fileExists(atPath: files.settingsURL.path), "dragging slider must not write settings.json")
                XCTAssertEqual(stage.offset, step, accuracy: 0.0001)
                XCTAssertEqual(strip.offset, step, accuracy: 0.0001)
            }
            XCTAssertTrue(U.texts(in: edgePage).contains("80%"))

            // Mouse-up commits once to settings.json.
            currentEvent = .leftMouseUp
            slider.doubleValue = 0.80
            U.trigger(slider)
            XCTAssertTrue(FileManager.default.fileExists(atPath: files.settingsURL.path))
            XCTAssertEqual(files.loadSettings().edgeStripOffset, 0.80, accuracy: 0.0001)

            // Non-drag / programmatic changes commit immediately.
            currentEvent = nil
            slider.doubleValue = 0.25
            U.trigger(slider)
            XCTAssertEqual(files.loadSettings().edgeStripOffset, 0.25, accuracy: 0.0001)
            XCTAssertEqual(stage.offset, 0.25, accuracy: 0.0001)
            XCTAssertEqual(strip.offset, 0.25, accuracy: 0.0001)

            // Closing the Settings window mid-drag flushes the unpersisted preview offset to settings.json.
            try FileManager.default.removeItem(at: files.settingsURL)
            currentEvent = .leftMouseDragged
            slider.doubleValue = 0.62
            U.trigger(slider)
            XCTAssertFalse(FileManager.default.fileExists(atPath: files.settingsURL.path))
            app.surfaces.settingsWindow?.window?.close()
            XCTAssertTrue(FileManager.default.fileExists(atPath: files.settingsURL.path), "closing Settings mid-drag must persist pending slider offset")
            XCTAssertEqual(files.loadSettings().edgeStripOffset, 0.62, accuracy: 0.0001)
        }

        // Stopping AppController mid-drag also flushes unpersisted slider preview changes to settings.json.
        let (app, files) = try U.appController(prefix: "stat3-slider-stop-flush", configure: {
            ($0.edgeStripEnabled, $0.edgeStripEdge, $0.edgeStripOffset) = (true, .right, 0.5)
        }, in: self)
        app.start()
        app.showSettings(page: .edgeStrip)
        let edgePage = try XCTUnwrap(app.settingsPageView)
        let slider = try XCTUnwrap(U.sliderLabeled("settings.edge.offset", in: edgePage))
        edgePage.currentEventType = { .leftMouseDragged }
        try FileManager.default.removeItem(at: files.settingsURL)
        slider.doubleValue = 0.73
        U.trigger(slider)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.settingsURL.path))
        app.stop()
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.settingsURL.path), "stopping AppController mid-drag must persist pending slider offset")
        XCTAssertEqual(files.loadSettings().edgeStripOffset, 0.73, accuracy: 0.0001)
    }
}
