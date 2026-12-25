import AppKit
import XCTest
@testable import Stat3Charts
@testable import Stat3Model
@testable import Stat3UI
import Stat3Sources
import Stat3Store

@MainActor
final class SettingsWindowTests: XCTestCase {
    private typealias U = UITestSupport
    private typealias H = SettingsTestHarness
    private typealias Page = SettingsWindowController.Page

    private struct WalkSnapshot { let switches: [(String, [String])], popups: [(String, [String])], edgeSliderLabel: String? }
    private static var cachedWalk: WalkSnapshot?

    private func accessibilityWalk() throws -> WalkSnapshot {
        if let cached = Self.cachedWalk { return cached }
        let h = try H(page: .overview)
        var switches: [(String, [String])] = [], popups: [(String, [String])] = [], edgeSliderLabel: String?
        func record(_ scope: String) {
            switches.append((scope, U.switches(in: h.content).map { $0.accessibilityLabel() ?? "" }))
            popups.append((scope, U.popups(in: h.content).map { $0.accessibilityLabel() ?? "" }))
        }
        for page in Page.allCases {
            if page != .overview { h.select(page) }
            if page == .edgeStrip { edgeSliderLabel = U.views(of: NSSlider.self, in: h.content).first?.accessibilityLabel() }
            record("\(page.rawValue) page")
        }
        for module in PopupModule.allCases {
            h.selectModule(module)
            record("\(module.rawValue) module page")
        }
        Self.cachedWalk = WalkSnapshot(switches: switches, popups: popups, edgeSliderLabel: edgeSliderLabel)
        return Self.cachedWalk!
    }

    func testSettingsWindowUsesTheReferenceShellAndRelocalizes() throws {
        let h = try H(fresh: true, trackChanges: true)
        XCTAssertTrue(try !h.content.bounds.isEmpty && h.pageView().contentHeight > 0 && h.window.frame.size == NSSize(width: 848, height: 640)
                      && h.window.title == "Stat3 Settings" && h.window.styleMask.contains(.resizable))
        XCTAssertEqual([NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].map { h.window.standardWindowButton($0)?.isEnabled }, [true, false, false])
        XCTAssertEqual(U.buttons(in: h.content).count { ($0.accessibilityLabel() ?? "").hasSuffix(": \(text("settings.customize"))") }, 4)

        h.select(.dock)
        h.window.setFrame(NSRect(x: 0, y: 0, width: 1000, height: 700), display: true)
        let scroll = try XCTUnwrap(U.firstScrollView(in: try h.layout())), expectedWidth = scroll.contentView.bounds.width
        XCTAssertTrue(try XCTUnwrap(scroll.documentView).frame.width == expectedWidth && expectedWidth > DS.Metrics.settingsContentMaxWidth)
        h.window.setFrame(NSRect(x: 0, y: 0, width: 848, height: 640), display: false)

        h.select(.general)
        h.assertText("Theme")
        let picker = try h.popup("settings.language")
        XCTAssertEqual(picker.itemTitles, AppLanguage.allCases.map { text($0.titleKey) })
        try h.assertPopup("settings.language", selected: AppLanguage.system)
        try pickCase(AppLanguage.simplifiedChinese, in: picker)
        XCTAssertEqual(h.written?.language, .simplifiedChinese)

        h.select(.edgeStrip)
        h.assertText("Screen Edge")
        XCTAssertTrue(U.switches(in: h.content).count == 2 && U.switches(in: h.content).contains { $0.accessibilityLabel() == text("settings.edge.autoHideFullScreen") })

        try U.withLanguage(.simplifiedChinese) {
            h.controller.rebuild()
            _ = try h.layout(size: NSSize(width: 848, height: 640))
            XCTAssertTrue(try !h.content.bounds.isEmpty && h.pageView().contentHeight > 0 && h.window.title == "Stat3 \u{8BBE}\u{7F6E}")
            h.assertText("\u{5C4F}\u{5E55}\u{8FB9}\u{7F18}")
            let sidebarLabels = Set(sidebarButtons(in: h.content).compactMap { $0.accessibilityLabel() })
            XCTAssertTrue(Page.allCases.allSatisfy { sidebarLabels.contains(text($0.titleKey)) })
            h.select(.overview)
            _ = try h.layout()
            h.assertText("\u{8D34}\u{53F3}\u{7F18}")
        }
    }

    func testEdgeStripDisplayPopupShowsDisconnectedDisplayAndAllowsReselectingMain() throws {
        let disconnectedTitle = text("settings.edgeStrip.display.disconnected")
        for (target, index) in [(EdgeStripDisplay.main, 1), (.primary, 0)] {
            let h = try H(settings: U.settings {
                ($0.edgeStripDisplay, $0.edgeStripDisplayID) = (.specific, "stat3-unplugged-display-id")
            }, page: .edgeStrip, fresh: true, trackChanges: true)
            let popup = try h.popup("settings.edge.display"), disconnectedIndex = popup.numberOfItems - 1
            XCTAssertTrue(popup.indexOfSelectedItem == disconnectedIndex && popup.selectedItem?.title == disconnectedTitle)
            U.selectPopup(popup, at: disconnectedIndex)
            XCTAssertEqual(h.writeCount, 0)
            U.selectPopup(popup, at: index)
            XCTAssertTrue(h.written?.edgeStripDisplay == target && h.written?.edgeStripDisplayID == nil && h.writeCount == 1
                          && popup.indexOfSelectedItem == index && !popup.itemTitles.contains(disconnectedTitle))
        }
        try U.withLanguage(.simplifiedChinese) {
            let h = try H(settings: U.settings {
                ($0.edgeStripDisplay, $0.edgeStripDisplayID) = (.specific, "stat3-unplugged-display-id")
            }, page: .edgeStrip, fresh: true)
            XCTAssertEqual(try h.popup("settings.edge.display").selectedItem?.title, text("settings.edgeStrip.display.disconnected"))
        }
    }

    func testMenuBarWidthMeterOmitsFillWhenUnmeasuredAndConstrainsReadoutInLTRAndRTL() throws {
        let bounds = NSRect(x: 0, y: 0, width: 420, height: 24)
        for isRTL in [false, true] {
            let unmeasured = MenuBarWidthMeter.geometry(in: bounds, used: 90, available: nil, isRTL: isRTL)
            XCTAssertTrue(unmeasured.fill == nil && !unmeasured.track.intersects(unmeasured.readout))
            U.assertApprox([(unmeasured.readout.width, MenuBarWidthMeter.readoutWidth), (isRTL ? unmeasured.readout.minX : unmeasured.readout.maxX, isRTL ? 0 : bounds.width)], accuracy: 0.5)
            for (used, available, expected) in [(50 as CGFloat, 200 as CGFloat, 0.25 as CGFloat?), (320, 200, 1.0), (0, 200, nil), (50, 0, nil)] {
                let geom = MenuBarWidthMeter.geometry(in: bounds, used: used, available: available, isRTL: isRTL)
                guard let expected else {
                    XCTAssertNil(geom.fill)
                    continue
                }
                let fill = try XCTUnwrap(geom.fill)
                U.assertApprox([(fill.width, geom.track.width * expected), (isRTL ? fill.maxX : fill.minX, isRTL ? geom.track.maxX : geom.track.minX)], accuracy: 0.5)
                U.assertRect(fill, inside: geom.track, accuracy: 0.5)
            }
        }
        try U.withVisualDefaults {
            @MainActor func raster(used: CGFloat, available: CGFloat?) throws -> U.PixelGrid {
                let meter = MenuBarWidthMeter()
                meter.frame = bounds
                meter.update(used: used, available: available, estimated: false)
                return try XCTUnwrap(U.rasterizeRGBA(meter, appearance: .aqua))
            }
            let zeroGrid = try raster(used: 0, available: nil), unmeasuredGrid = try raster(used: 90, available: nil), measuredGrid = try raster(used: 90, available: 180)
            let trackX = 0...Int(230 * zeroGrid.scale), trackY = 0...(zeroGrid.height - 1)
            XCTAssertTrue(unmeasuredGrid.differingPixelCount(from: zeroGrid, xRange: trackX, yRange: trackY) == 0
                          && measuredGrid.differingPixelCount(from: unmeasuredGrid, xRange: trackX, yRange: trackY) > 20)
        }
    }

    func testMenuBarWidthMeterGuardsNonFiniteAndExtremeValues() {
        let meter = MenuBarWidthMeter()
        meter.frame = NSRect(x: 0, y: 0, width: 420, height: 24)
        for (used, available, estimated, expected) in [
            (CGFloat.nan, CGFloat?.some(180), false, "— / 180 pt"),
            (.infinity, .nan, false, "— pt"),
            (-.infinity, .infinity, true, "— pt · \(text("settings.menubar.estimated"))"),
            (-25, 200, false, "0 / 200 pt"),
            (1e30, 1e30, false, "1000000 / 1000000 pt"),
        ] {
            meter.update(used: used, available: available, estimated: estimated)
            XCTAssertEqual(meter.readout, expected)
            XCTAssertEqual(meter.accessibilityValue() as? String, expected)
        }
    }

    func testLiveLanguageSwitchRebuildsSettingsShellOnce() async throws {
        try await U.withVisualDefaults(language: .english, restoreMenus: true) {
            let (app, files) = try U.appController(prefix: "stat3-lang-single-rebuild", configure: { $0.language = .english }, in: self)
            defer { app.stop() }
            app.showSettings(page: .general)
            let controller = try XCTUnwrap(app.surfaces.settingsWindow), window = try XCTUnwrap(controller.window)
            for (target, viaPicker, expectedTitle, expectedText) in [
                (AppLanguage.simplifiedChinese, true, "Stat3 \u{8BBE}\u{7F6E}", "\u{4E3B}\u{9898}" as String?),
                (.english, true, "Stat3 Settings", "Theme"), (.simplifiedChinese, false, "Stat3 \u{8BBE}\u{7F6E}", nil),
            ] {
                let buildsBefore = controller.pageBuildCount
                if viaPicker { try pickCase(target, in: try XCTUnwrap(U.popupLabeled("settings.language", in: try U.laidOutContent(of: controller)))) }
                else {
                    var external = files.loadSettings()
                    external.language = target
                    app.updateSettings(external)
                }
                XCTAssertEqual(controller.pageBuildCount, buildsBefore)
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { c.resume() } }
                XCTAssertTrue(controller.pageBuildCount == buildsBefore + 1 && window.title == expectedTitle)
                if let expectedText { XCTAssertTrue(try labelTexts(in: U.laidOutContent(of: controller)).contains(expectedText)) }
            }
        }
    }

    func testTheDiagnosticsDisclosureListsEveryMetricSource() throws {
        let h = try H(page: .diagnostics)
        h.assertKey("settings.diagnostics.note", present: false)
        try h.click("settings.diagnostics.provenance")
        h.assertKey("settings.diagnostics.note")
        let body = h.joinedTexts()
        for needle in BuiltinMetrics.all.map(\.name.rawValue) + ["host_processor_info", "IOReport Energy Model", "sysctl NET_RT_IFLIST2", String(format: text("settings.diagnostics.retention"), 1, 24, 7)] {
            XCTAssertTrue(body.contains(needle), "missing \(needle)")
        }
    }

    func testTheAppearancePageOffersTheChartStyleSwitch() throws {
        try U.withVisualDefaults(chartStyle: .fineTicks) {
            let h = try H(page: .general, trackChanges: true), control = try h.segmented("settings.chartStyle")
            XCTAssertTrue(control.segmentCount == ChartStyle.allCases.count && control.selectedSegment == ChartStyle.allCases.firstIndex(of: .fineTicks)
                          && (0..<control.segmentCount).map { control.label(forSegment: $0) ?? "" } == ChartStyle.allCases.map { text($0.titleKey) })
            try pickCase(ChartStyle.pixelMatrix, in: control)
            XCTAssertTrue(h.written?.chartStyle == .pixelMatrix && DS.chartStyle == .pixelMatrix)
        }
    }

    func testAFileWithoutAChartStyleDecodesAsFineTicks() throws {
        XCTAssertEqual([try U.decode(UserSettings.self, "{}").chartStyle, try U.roundTrip(U.settings { $0.chartStyle = .pixelMatrix }).chartStyle], [.fineTicks, .pixelMatrix])
    }

    func testTheDiagnosticsReceiverIsOffByDefaultAndShowsLiveStatus() throws {
        let h = try H(page: .diagnostics, trackChanges: true)
        try h.assertSwitch("settings.otlpEnabled", .off)
        h.assertKey("settings.otlp.status.off")
        h.assertKey("settings.diagnostics.source.otlp", present: false)
        try h.setSwitch("settings.otlpEnabled", .on)
        XCTAssertEqual(h.written?.otlpEnabled, true)
        h.tick(U.otlpSnapshot(received: 10, dropped: 2, listener: nil))
        h.select(.diagnostics)
        let delivered = h.texts()
        XCTAssertTrue(delivered.contains("OTLP") && delivered.contains { $0.contains("10") && $0.contains("2") })

        let live = try H(settings: U.settings { $0.otlpEnabled = true }, page: .diagnostics)
        live.assertText(L10n.shared.text("settings.otlp.status.starting", 4318))
        live.assertText(L10n.shared.text("settings.otlp.status.listening", 4318), present: false)
        live.tick(U.otlpSnapshot(received: 7))
        live.select(.diagnostics)
        live.assertText(L10n.shared.text("settings.diagnostics.source.ok", count: 7))
    }

    func testTheDiagnosticsExplainsMissingUnitsAndAnEstimatedMenuBarWidth() throws {
        let h = try H(page: .diagnostics) { $0.menuBarAreaEstimated = true }
        try h.click("settings.diagnostics.provenance")
        for key: LocalizationKey in ["settings.diagnostics.note.missingUnits", "settings.diagnostics.note.estimatedWidth"] { h.assertKey(key, joined: true) }
        h.controller.menuBarAreaEstimated = false
        h.select(.diagnostics)
        h.assertKey("settings.diagnostics.note.estimatedWidth", joined: true, present: false)
    }

    func testTheMachineIdentityStaysInsideTheProvenanceDisclosure() throws {
        let identity = MachineIdentity(hostName: "parity-host", cpuModel: "Apple M4 Pro", osVersion: "Version 27.0", architecture: "arm64")
        let h = try H(page: .diagnostics) { $0.update(snapshot: AppSnapshot(machine: identity), layout: nil) }
        h.assertText(identity.summary, joined: true, present: false)
        try h.click("settings.diagnostics.provenance")
        h.assertText(identity.summary, joined: true)
    }

    func testMenuBarRowsReorderPruneModesAndKeepLastRow() throws {
        try U.withLanguage(.english) {
            let cpu = U.card(BuiltinMetrics.cpuUtilization), memory = U.card(BuiltinMetrics.memoryUtilization)
            var written: SurfaceLayout?
            let h = try H(page: .menuBar, fresh: true) {
                $0.onAction = { if case .updateLayout(let layout) = $0 { written = layout } }
                $0.update(snapshot: .empty, layout: U.menuBarLayout([cpu]))
            }
            let cpuTitle = L10n.shared.text(try XCTUnwrap(BuiltinMetrics.display(for: BuiltinMetrics.cpuUtilization.name)).title)
            let width = try XCTUnwrap(U.descendants(of: h.content).first { $0.isAccessibilityElement() && $0.accessibilityLabel() == text("settings.menubar.width") })
            XCTAssertTrue(try !buttonLabeled(L10n.shared.text("settings.menuBar.remove", cpuTitle), in: h.content).isEnabled
                          && !(width.accessibilityValue() as? String ?? "").isEmpty && U.buttons(in: h.content).contains { $0.accessibilityLabel() == text("settings.menubar.add") })

            let cpuOptions = MenuBarOptions(volume: "/"), memoryOptions = MenuBarOptions(volume: "/Volumes/Data")
            var twoSlot = U.menuBarLayout([cpu, memory])
            for (card, mode, options) in [(cpu, MenuBarMode.cores, cpuOptions), (memory, .pie, memoryOptions)] {
                twoSlot.setMenuBarMode(mode, for: card.id)
                twoSlot.setMenuBarOptions(options, for: card.id)
            }
            h.tick(layout: twoSlot)
            h.select(.menuBar)

            let rows = U.views(of: NSImageView.self, in: h.content).filter { $0.accessibilityLabel() == text("settings.slot.reorder") }.compactMap(\.superview).sorted { $0.frame.minY < $1.frame.minY }
            XCTAssertEqual(rows.count, 2)
            try U.dragInWindow(rows[0], from: rows[0].convert(NSPoint(x: 8, y: 22), to: nil), to: rows[1].convert(NSPoint(x: 8, y: 30), to: nil), windowNumber: h.window.windowNumber)
            XCTAssertEqual(written?.cards.map(\.id), [memory.id, cpu.id])

            h.controller.currentConfiguration.setLayout(twoSlot)
            try h.pageView().removeSlot(id: memory.id, on: .menuBar)
            let pruned = try XCTUnwrap(written)
            XCTAssertTrue(pruned.cards.map(\.id) == [cpu.id] && pruned.menuBarMode(for: cpu.id) == .cores && pruned.menuBarOptions(for: cpu.id) == cpuOptions
                          && pruned.menuBarMode(for: memory.id) == nil && pruned.menuBarOptions(for: memory.id) == nil)

            h.controller.currentConfiguration.setLayout(SurfaceLayout(surface: .edgeStrip, cards: [cpu]))
            h.select(.edgeStrip)
            XCTAssertTrue(try buttonLabeled(L10n.shared.text("settings.edgeStrip.remove", cpuTitle), in: h.content).isEnabled)
        }
    }

    func testALongPageKeepsItsScrollPositionWhenThePageReappears() throws {
        let h = try H(module: .network, fresh: true)
        let scroll = try XCTUnwrap(U.firstScrollView(in: h.content)), document = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(document.frame.height, scroll.contentView.bounds.height)
        let scrolled = min(120, document.frame.height - scroll.contentView.bounds.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: scrolled))
        h.controller.rebuild()
        let rebuilt = try XCTUnwrap(U.firstScrollView(in: try h.layout()))
        XCTAssertEqual(rebuilt.contentView.bounds.origin.y, scrolled, accuracy: 0.5)
        h.select(.general)
        XCTAssertEqual(rebuilt.contentView.bounds.origin.y, 0, accuracy: 0.5)
    }

    func testModulesSidebarResetAndDiskRowOrder() throws {
        let h = try H(module: .network)
        h.assertKey("settings.modules.bandwidthFormat")
        h.select(.general)
        h.select(.modules)
        h.assertKey("settings.modules.bandwidthFormat", present: false)
        XCTAssertEqual(U.navigationButtons(in: h.content).count, 7)

        h.selectModule(.disk)
        let labels = h.texts(), expected: [LocalizationKey] = ["settings.modules.processSort", "settings.modules.activityGraph", "settings.modules.activityPlacement", "settings.modules.purgeable"]
        let positions = expected.compactMap { labels.firstIndex(of: text($0)) }
        XCTAssertTrue(positions.count == expected.count && positions == positions.sorted())

        for (fanIndex, expectedLabel, absentLabel) in [
            ("1", L10n.shared.text("panel.fan.numbered", count: 2), text("panel.fan") as String?), ("0", text("panel.fan"), nil),
        ] {
            let sensors = try H(module: .sensors, fresh: true) { $0.snapshot = U.snapshot([U.series(BuiltinMetrics.fanSpeed, 1_800, attributes: ["fan": fanIndex])]) }
            let switchLabels = U.switches(in: sensors.content).compactMap { $0.accessibilityLabel() }
            XCTAssertTrue(switchLabels.contains(expectedLabel) && (absentLabel == nil || !switchLabels.contains(absentLabel!)))
        }
    }

    func testThePopupPageShowsTheDemoWithoutDuplicateCardRows() throws {
        try U.withLanguage(.english) {
            let h = try H(page: .popup) {
                $0.currentConfiguration.setLayout(SurfaceLayout(surface: .popup, cards: [
                    Card(title: .localized("popup.network"), layout: .row([])), Card(title: .localized("popup.cpu"), layout: .row([])), Card(layout: .row([])),
                ]))
            }
            let titles = Set(U.navigationButtons(in: h.content).compactMap { $0.accessibilityLabel() })
            XCTAssertTrue(try XCTUnwrap(U.views(of: PopupPreviewView.self, in: h.content).first).mode != nil
                          && !titles.contains(text("popup.cpu")) && !titles.contains(text("popup.network")) && titles.contains(text("settings.popup.edit")))
        }
    }

    func testEverySettingsSwitchCarriesItsRowName() throws {
        let walk = try accessibilityWalk()
        XCTAssertGreaterThan(assertNonEmptyControlLabels(walk.switches, kind: "switch"), 10)
        let general = walk.switches.first { $0.0 == "general page" }?.1 ?? [], cpu = walk.switches.first { $0.0 == "cpu module page" }?.1 ?? []
        XCTAssertTrue(general.contains(text("settings.row.pause")) && general.contains(text("settings.row.launchAtLogin"))
                      && cpu.contains(text("settings.row.combineProcesses")) && walk.edgeSliderLabel == text("settings.edge.offset"))
    }

    func testEverySettingsPopupCarriesItsRowName() throws {
        XCTAssertGreaterThan(assertNonEmptyControlLabels(try accessibilityWalk().popups, kind: "pop-up"), 20)
    }

    func testTheNavigationAndThemeRowsAreAccessibilityButtons() throws {
        let overview = try H(page: .overview, fresh: true), status = try XCTUnwrap(U.views(of: OverviewStatusView.self, in: overview.content).first)
        XCTAssertTrue(status.isAccessibilityElement() && status.accessibilityRole() == .staticText && status.accessibilityLabel() == text("settings.status.running"))
        overview.apply { $0.collectionPaused = true }
        XCTAssertEqual(status.accessibilityLabel(), text("settings.status.paused"))

        overview.select(.diagnostics)
        let pageView = try overview.pageView(), disclosure = try overview.button("settings.diagnostics.provenance"), ltrImage = try XCTUnwrap(disclosure.image?.tiffRepresentation)
        pageView.userInterfaceLayoutDirection = .rightToLeft
        XCTAssertNotEqual(disclosure.image?.tiffRepresentation, ltrImage)
        for (expanded, rtl, symbol) in [(false, false, "chevron.right"), (false, true, "chevron.left"), (true, true, "chevron.down")] {
            XCTAssertEqual(disclosureChevronSymbol(expanded: expanded, isRTL: rtl), symbol)
        }

        let h = try H(page: .modules), rows = U.navigationButtons(in: h.content)
        XCTAssertTrue(rows.count == 7 && rows.allSatisfy { $0.isAccessibilityElement() && $0.accessibilityRole() == .button && !($0.accessibilityLabel() ?? "").isEmpty })
        XCTAssertTrue(try XCTUnwrap(rows.first { $0.accessibilityLabel() == text("metric.disk.title") }).accessibilityPerformPress())
        _ = try h.layout()
        h.assertKey("settings.modules.processRows")

        h.select(.general)
        let labelled = Dictionary(U.descendants(of: try h.layout()).filter { $0.isAccessibilityElement() && $0.accessibilityRole() == .button }.compactMap { el in el.accessibilityLabel().map { ($0, el) } }, uniquingKeysWith: { _, latest in latest })
        for theme in ColorTheme.allCases { XCTAssertNotNil(labelled[text(theme.titleKey)]) }
        XCTAssertEqual(try XCTUnwrap(labelled[text(h.controller.settings.theme.titleKey)]).accessibilityValue() as? String, text("settings.theme.selected"))
    }

    func testTheSidebarRowsAreKeyboardReachableAndSwitchPages() throws {
        let h = try H(page: .dock), rows = sidebarButtons(in: h.content)
        XCTAssertTrue(rows.count == Page.allCases.count && rows.allSatisfy(\.acceptsFirstResponder))
        try XCTUnwrap(rows.first { $0.accessibilityLabel() == "General & Appearance" }).performClick(nil)
        h.assertText("Bandwidth")
    }

    func testTheSidebarUsesTheReferencesSymbols() {
        XCTAssertEqual(Page.allCases.map(\.symbol), ["square.grid.2x2", "menubar.rectangle", "macwindow", "rectangle.portrait.and.arrow.right", "dock.rectangle", "square.stack.3d.up", "stethoscope", "gearshape"])
    }

    func testTheTabOrderStartsInTheSidebarAndSkipsScrollers() throws {
        let h = try H(page: .dock), start = try XCTUnwrap(h.window.initialFirstResponder)
        XCTAssertTrue(hasSidebarAncestor(start))
        var chain: [NSView] = [], node: NSView? = start
        while let current = node, chain.count < 400 {
            chain.append(current)
            node = current.nextKeyView === start ? nil : current.nextKeyView
        }
        XCTAssertTrue(!chain.contains { $0 is NSScroller } && chain.contains { $0 is NSSwitch || $0 is NSPopUpButton } && chain.prefix { hasSidebarAncestor($0) }.count == Page.allCases.count)
    }

    func testTabEntersTheSidebarWhenTheWindowItselfHasFocus() throws {
        let h = try H(page: .dock), first = try XCTUnwrap(h.window.initialFirstResponder)
        h.window.makeFirstResponder(nil)
        XCTAssertTrue(h.window.firstResponder === h.window)
        for (shift, expected) in [(false, first), (false, first.nextKeyView), (true, first)] {
            h.window.keyDown(with: try U.tabEvent(in: h.window, shift: shift))
            XCTAssertTrue(h.window.firstResponder === expected)
        }
    }

    func testSettingsTextFieldsForwardTabAndBacktabAndSingleStopClearsStaleKeyLoop() throws {
        for (makeHarness, fieldOf) in [
            ({ try H(module: .network, orderFront: true) { $0.snapshot = U.networkInterfacesSnapshot(includeInactive: false) } }, { try XCTUnwrap(U.controls(of: NSSearchField.self, in: $0.content).first) }),
            ({ try H(page: .diagnostics, orderFront: true, fresh: true) }, { try $0.textField(id: "settings.otlp.port") }),
        ] as [(() throws -> H, (H) throws -> NSTextField)] {
            let h = try makeHarness()
            defer { h.close() }
            let field = try fieldOf(h), pageView = try h.pageView(), next = try XCTUnwrap(field.nextKeyView), previous = try XCTUnwrap(field.previousKeyView)
            XCTAssertTrue(field.delegate === pageView)
            for (selector, expected) in [(#selector(NSResponder.insertTab(_:)), next), (#selector(NSResponder.insertBacktab(_:)), previous)] {
                XCTAssertTrue(h.window.makeFirstResponder(field))
                let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
                XCTAssertTrue(pageView.control(field, textView: editor, doCommandBy: selector) && h.window.firstResponder === expected)
            }
        }
        let w = TabLoopWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        defer { w.close() }
        WindowPresentation.configure(w)
        let first = NSButton(title: "First", target: nil, action: nil), second = NSButton(title: "Second", target: nil, action: nil)
        [first, second].forEach { w.contentView?.addSubview($0) }
        w.installKeyViewLoop([first, second])
        XCTAssertTrue(first.nextKeyView === second && second.nextKeyView === first)
        w.installKeyViewLoop([first])
        XCTAssertTrue(w.initialFirstResponder === first && first.nextKeyView == nil && first.previousKeyView == nil)
    }

    func testChoosingTheDisplayedPageKeepsKeyboardFocusOnItsControl() throws {
        let h = try H(page: .general), popup = try XCTUnwrap(U.popups(in: h.content).first)
        h.window.makeFirstResponder(popup)
        h.select(.general)
        let rebuilt = try XCTUnwrap(h.window.firstResponder as? NSPopUpButton)
        XCTAssertTrue(rebuilt === popup && rebuilt.action == popup.action)
    }

    func testAPageRebuildKeepsTheSameOverviewCardFocused() throws {
        let h = try H(fresh: true), switches = U.switches(in: h.content)
        XCTAssertGreaterThanOrEqual(switches.count, 4)
        let (focused, place) = try assertRebuiltSwitchFocus(switches[1], in: h.window) {
            h.controller.rebuild()
            _ = try h.layout()
        }
        XCTAssertEqual(focused.convert(focused.bounds, to: nil), place)
    }

    func testALiveSnapshotTickKeepsTheFocusedOverviewCardInPlace() throws {
        let h = try H(orderFront: true)
        defer { h.close() }
        let target = try XCTUnwrap(U.switches(in: h.content).dropFirst().first)
        h.window.makeFirstResponder(target)
        h.tick()
        XCTAssertTrue(h.window.firstResponder === target)
    }

    func testASettingsCommitKeepsTheFocusedControl() throws {
        let h = try H(page: .general, orderFront: true, fresh: true)
        defer { h.close() }
        let toggle = try h.switchControl("settings.row.pause")
        XCTAssertEqual(toggle.state, .off)
        h.window.makeFirstResponder(toggle)
        toggle.performClick(nil)
        h.content.layoutSubtreeIfNeeded()
        let focused = try XCTUnwrap(h.window.firstResponder as? NSSwitch)
        XCTAssertTrue(focused === toggle && focused.accessibilityLabel() == text("settings.row.pause") && focused.state == .on)
    }

    func testTypingInTheCatalogSearchKeepsFocusAndCaretAcrossARebuild() throws {
        let net = try H(module: .network, orderFront: true) { $0.snapshot = U.networkInterfacesSnapshot(includeInactive: false) }
        defer { net.close() }
        let search = try XCTUnwrap(U.controls(of: NSSearchField.self, in: net.content).first)
        net.window.makeFirstResponder(search)
        let editor = try XCTUnwrap(search.currentEditor() as? NSTextView)
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: 0))
        editor.insertText("u", replacementRange: editor.selectedRange())
        U.trigger(search)
        net.content.layoutSubtreeIfNeeded()
        let rebuiltSearch = try XCTUnwrap(U.controls(of: NSSearchField.self, in: net.content).first), rebuiltEditor = try XCTUnwrap(net.window.firstResponder as? NSTextView)
        XCTAssertTrue(rebuiltSearch.stringValue == "u" && rebuiltEditor.delegate === rebuiltSearch && rebuiltEditor.selectedRange() == NSRange(location: 1, length: 0))
        rebuiltEditor.insertText("x", replacementRange: rebuiltEditor.selectedRange())
        XCTAssertEqual([rebuiltEditor.string, rebuiltSearch.stringValue], ["ux", "ux"])
    }

    func testAStructuralSnapshotRebuildKeepsTheFocusedDiagnosticsToggle() throws {
        let diag = try H(settings: U.settings { $0.otlpEnabled = true }, page: .diagnostics, orderFront: true)
        defer { diag.close() }
        let (focused, place) = try assertRebuiltSwitchFocus(try diag.switchControl("settings.otlpEnabled"), in: diag.window) { diag.tick(U.otlpSnapshot(received: 4)) }
        let restored = focused.convert(focused.bounds, to: nil)
        XCTAssertTrue(focused.accessibilityLabel() == text("settings.otlpEnabled") && restored.size == place.size && restored.minX == place.minX)
    }

    func testSurfacePresenterLifecycleSyncQueriesAndPresentation() throws {
        try U.withVisualDefaults(language: .english) {
            let (session, presenter, controller, window) = try adoptedSettings(prefix: "stat3-presenter-lifecycle", settings: U.settings { $0.otlpEnabled = true }, page: .diagnostics)
            defer { window.close() }
            @MainActor func assertDetached(line: UInt = #line) throws { XCTAssertTrue(try controller.pageView == nil && XCTUnwrap(window.contentView, line: line).subviews.isEmpty, line: line) }

            let initialPageView = try XCTUnwrap(controller.pageView), listening4318 = AppSnapshot(otlpListener: .listening(port: 4318))
            presenter.syncSettingsWindow(listening4318, rebuild: true)
            XCTAssertIdentical(controller.pageView, initialPageView)

            controller.showWindow(nil)
            let visiblePageView = try XCTUnwrap(controller.pageView), visibleContent = try XCTUnwrap(window.contentView)
            let toggleBefore = try XCTUnwrap(U.switchLabeled("settings.otlpEnabled", in: visibleContent))
            presenter.refreshHistoryInfo(clearFailed: true)
            XCTAssertTrue(visiblePageView !== initialPageView && controller.isWindowVisible && controller.pageView === visiblePageView
                          && U.switchLabeled("settings.otlpEnabled", in: visibleContent) === toggleBefore && labelTexts(in: visibleContent).contains(text("settings.diagnostics.history.clearFailed")))

            window.close()
            XCTAssertTrue(!window.isVisible && !controller.isWindowVisible && controller.pageView == nil)
            (controller.currentConfiguration, controller.historyDatabasePath, controller.snapshot) = (Configuration(layouts: []), nil, .empty)
            presenter.update(listening4318)
            XCTAssertTrue(controller.currentConfiguration.layouts.isEmpty && controller.historyDatabasePath == nil && controller.snapshot.otlpListener != .listening(port: 4318))

            try U.withLanguage(.simplifiedChinese) {
                presenter.rebuildLocalized(AppSnapshot(otlpListener: .listening(port: 4319)))
                try assertDetached()
                presenter.refreshHistoryInfo(clearFailed: true, rebuild: true)
                try assertDetached()
                controller.showWindow(nil)
                let shown = labelTexts(in: try U.laidOutContent(of: controller))
                XCTAssertTrue(!controller.currentConfiguration.layouts.isEmpty && controller.historyDatabasePath == session.historyDatabasePath
                              && controller.pageView != nil && window.title == "Stat3 \u{8BBE}\u{7F6E}" && controller.historyClearFailed
                              && controller.snapshot.otlpListener == .listening(port: 4319)
                              && shown.contains(L10n.shared.text("settings.otlp.status.listening", 4319)) && shown.contains(text("settings.diagnostics.history.clearFailed")))
            }
        }

        var pageChanges: [Page] = []
        let (session, presenter, controller, window) = try adoptedSettings(prefix: "stat3-presenter-gated", page: .overview, onPageChange: { pageChanges.append($0) })
        defer { window.close() }
        XCTAssertFalse(SettingsWindowController.shouldRepaint(nil) || SettingsWindowController.shouldRepaint(window))
        try Data(repeating: 0x2A, count: 2_048).write(to: URL(fileURLWithPath: session.historyDatabasePath))
        controller.showWindow(nil)
        for (page, ticks, history, menuBar) in [
            (Page?.none, 2, 0, 0), (.general, 1, 0, 0), (.menuBar, 0, 0, 1), (.none, 1, 0, 2), (.diagnostics, 0, 1, 3), (.overview, 1, 1, 3),
        ] {
            if let page { controller.select(page) }
            for _ in 0..<ticks { presenter.update(.empty) }
            XCTAssertEqual([presenter.historySizeQueryCount, presenter.menuBarWidthQueryCount], [history, menuBar])
            if page == .diagnostics {
                let diagLabels = labelTexts(in: try U.laidOutContent(of: controller))
                XCTAssertTrue(controller.historyDatabasePath == session.historyDatabasePath && controller.historyDatabaseSize == 2_048
                              && !diagLabels.contains { $0.contains("history.sqlite") && $0.contains("\u{2014}") })
            }
        }
        XCTAssertEqual(pageChanges, [.general, .menuBar, .diagnostics, .overview])

        let cpu = U.card(BuiltinMetrics.cpuUtilization), memory = U.card(BuiltinMetrics.memoryUtilization)
        let duplicateConfig = Configuration(layouts: [U.menuBarLayout([cpu]), U.menuBarLayout([memory])])
        session.setConfiguration(duplicateConfig)
        controller.currentConfiguration = duplicateConfig
        presenter.syncSettingsWindow(.empty)
        XCTAssertEqual(controller.currentConfiguration.layout(for: .menuBar)?.cards.map(\.id), [cpu.id])

        let (_, p2, c2, w2) = try adoptedSettings(prefix: "stat3-present-once", page: .overview)
        defer { w2.close() }
        for (page, module) in [(Page.diagnostics, PopupModule?.none), (.modules, .network)] {
            let buildsBefore = c2.pageBuildCount, presentsBefore = WindowPresentation.presentCount
            p2.presentSettingsWindow(c2, snapshot: .empty, page: page, module: module)
            XCTAssertTrue(c2.selectedPage == page && (module == nil || c2.openModule == module) && p2.historySizeQueryCount == 1
                          && SettingsWindowController.shouldRepaint(w2))
            XCTAssertEqual([c2.pageBuildCount, WindowPresentation.presentCount], [buildsBefore + 1, presentsBefore + 1])
        }
    }

    func testSidebarHonorsReduceTransparency() throws {
        var reduced = false
        let h = try H(page: .dock, fresh: true)
        h.controller.isReduceTransparencyEnabled = { reduced }
        h.controller.refreshDisplayEnvironment(refreshPage: false)
        let sidebar = try XCTUnwrap(U.views(of: NSVisualEffectView.self, in: h.content).first { $0.material == .sidebar })
        let sidebarView = try XCTUnwrap(sidebarButtons(in: h.content).first?.superview)
        XCTAssertEqual(sidebar.state, .followsWindowActiveState)
        reduced = true
        h.controller.refreshDisplayEnvironment(refreshPage: false)
        XCTAssertTrue(sidebar.state == .inactive && abs((sidebarView.layer?.backgroundColor?.alpha ?? 0) - 1) < 0.001)
    }

    func testShowSettingsPreservesUserWindowPositionWhenAlreadyVisible() throws {
        try U.withSettingsApp(prefix: "stat3-settings-origin", page: .overview, start: false, in: self) { app, _, page in
            let window = try XCTUnwrap(page.window)
            XCTAssertTrue(window.isVisible)
            let initial = window.frame
            let screen = window.screen ?? NSScreen.main
            let visible = screen?.visibleFrame
            let targetX: CGFloat = if let visible {
                initial.maxX + 87 <= visible.maxX ? initial.origin.x + 87 : max(visible.minX, initial.origin.x - 87)
            } else { initial.origin.x + 87 }
            let targetY: CGFloat = if let visible {
                initial.minY - 43 >= visible.minY ? initial.origin.y - 43 : min(max(visible.minY, visible.maxY - initial.height), initial.origin.y + 43)
            } else { initial.origin.y - 43 }
            let constrained = window.constrainFrameRect(NSRect(origin: NSPoint(x: targetX, y: targetY), size: initial.size), to: screen)
            window.setFrameOrigin(constrained.origin)
            let userOrigin = window.frame.origin
            XCTAssertNotEqual(userOrigin, initial.origin)
            app.showSettings(page: .general)
            U.assertApprox([(window.frame.origin.x, userOrigin.x), (window.frame.origin.y, userOrigin.y)], accuracy: 0.5)
            XCTAssertEqual(app.surfaces.settingsWindow?.selectedPage, .general)
        }
    }

    func testDiagnosticsOTLPPortCommitAndGuideCopy() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("stat3.settings-otlp.\(UUID().uuidString)"))
        defer { pasteboard.clearContents() }
        let h = try H(page: .diagnostics, height: 720, orderFront: true, fresh: true, trackChanges: true) { $0.pasteboard = pasteboard }
        defer { h.close() }
        try h.click("settings.diagnostics.otlp.guide")
        let rendered = h.texts()
        XCTAssertTrue(rendered.contains { $0.contains("OTEL_EXPORTER_OTLP_PROTOCOL=http/protobuf") } && !rendered.contains { $0.contains("OTEL_EXPORTER_OTLP_PROTOCOL=http/json") })

        let stale = LocalOTLPGuide.testCommand(now: U.referenceDate)
        h.controller.pageView?.otlpGuideCommand = stale
        try h.click("settings.diagnostics.otlp.copyCommand")
        let copied = try XCTUnwrap(pasteboard.string(forType: .string))
        XCTAssertTrue(try copied != stale && copied.contains("Content-Type: application/json")
                      && XCTUnwrap(Int64(XCTUnwrap(copied.firstMatch(of: #/"timeUnixNano":"(\d+)"/#)).1)) > 1_700_000_000_000_000_000)

        XCTAssertEqual(try h.textField(id: "settings.otlp.port").cell?.sendsActionOnEndEditing, true)
        for (raw, expected, commit) in [("14319", 14_319 as UInt16, { h.window.makeFirstResponder(nil) }), ("14321", 14_321 as UInt16, { h.select(.general) })] {
            let field = try h.textField(id: "settings.otlp.port")
            h.window.makeFirstResponder(field)
            try XCTUnwrap(field.currentEditor() as? NSTextView).string = raw
            commit()
            XCTAssertEqual([h.written?.otlpPort, h.controller.settings.otlpPort], [expected, expected])
        }
        h.select(.diagnostics)
        XCTAssertEqual(try h.textField(id: "settings.otlp.port").stringValue, "14321")
    }

    func testBackupImportResetAndImmediateLayoutExport() throws {
        try U.withVisualDefaults(theme: .aurora, chartStyle: .fineTicks) {
            let directory = try U.tempDirectory(prefix: "stat3-backup-order", in: self)
            var events: [String] = [], writtenPages: [String?] = []
            let h = try H(page: .general, fresh: true, configure: {
                $0.onAction = { action in
                    switch action {
                    case .applyBackup: events.append("applyBackup")
                    case .resetConfiguration: events.append("resetConfiguration")
                    default: break
                    }
                }
            }, onChange: {
                events.append("onChange")
                writtenPages.append($0.settingsPage)
            })
            let customCard = U.card(BuiltinMetrics.gpuUtilization, chart: .ring)
            let customConfig = U.config(with: [U.menuBarLayout([customCard]), SurfaceLayout(surface: .popup, cards: [customCard])])
            var importedSettings = backupTestSettings(sampleInterval: .slow)
            importedSettings.settingsPage = Page.dock.rawValue
            let backupURL = try U.writeBackup(settings: importedSettings, configuration: customConfig, in: directory, named: "backup.json")

            for (expectedEvent, run) in [("applyBackup", { try h.pageView().importConfiguration(from: backupURL) }), ("resetConfiguration", { try h.click("settings.configuration.reset") })] {
                (events, writtenPages) = ([], [])
                try run()
                XCTAssertTrue(events == [expectedEvent, "onChange"] && writtenPages == [Page.general.rawValue])
            }

            @MainActor func assertPersisted(_ app: AppController, files: ConfigurationStore, expected: UserSettings, statusKey: LocalizationKey, line: UInt = #line) throws -> SettingsPageView {
                let stored = files.loadSettings(), updatedPage = try XCTUnwrap(app.settingsPageView, line: line)
                updatedPage.layoutSubtreeIfNeeded()
                XCTAssertTrue(backupFields(stored) == backupFields(expected) && stored.settingsPage == Page.general.rawValue && labelTexts(in: updatedPage).contains(text(statusKey)), line: line)
                return updatedPage
            }
            @MainActor func clickReset(in view: NSView) throws { try XCTUnwrap(U.buttonTitled("settings.configuration.reset", in: view)).performClick(nil) }

            try U.withSettingsApp(prefix: "stat3-backup-popup", page: .general, in: self) { app, files, page in
                @MainActor func popupCardIDs(_ target: AppController) -> [UUID]? { target.surfaces.popup.isVisible ? target.surfaces.popup.rows.map(\.view.card.id) : nil }
                let factoryPopupCount = Configuration.factory.layout(for: .popup)?.cards.count
                app.togglePopup()
                XCTAssertEqual(popupCardIDs(app)?.count, factoryPopupCount)

                try page.importConfiguration(from: backupURL)
                let importedPage = try assertPersisted(app, files: files, expected: importedSettings, statusKey: "settings.configuration.imported")
                XCTAssertTrue(files.loadConfiguration().layout(for: .menuBar)?.cards.map(\.id) == [customCard.id]
                              && U.switchLabeled("settings.row.pause", in: importedPage)?.state == .on && popupCardIDs(app) == [customCard.id])

                try clickReset(in: importedPage)
                _ = try assertPersisted(app, files: files, expected: .factory, statusKey: "settings.configuration.resetDone")
                XCTAssertTrue(popupCardIDs(app) == files.loadConfiguration().layout(for: .popup)?.cards.map(\.id) && popupCardIDs(app)?.count == factoryPopupCount)

                try files.saveSettings(backupTestSettings(chartStyle: .pixelMatrix))
                try files.saveConfiguration(U.config(with: [U.menuBarLayout([U.card(BuiltinMetrics.cpuUtilization)])]))
                let reloaded = AppController(files: files, machine: .appleSilicon)
                reloaded.start()
                defer { reloaded.stop() }
                reloaded.showSettings(page: .general)
                try clickReset(in: try XCTUnwrap(reloaded.settingsPageView))
                _ = try assertPersisted(reloaded, files: files, expected: .factory, statusKey: "settings.configuration.resetDone")
                XCTAssertEqual(files.loadConfiguration().layout(for: .menuBar)?.cards.count, Configuration.factory.layout(for: .menuBar)?.cards.count)
            }
        }

        let layoutHarness = try H(page: .menuBar, fresh: true) { $0.currentConfiguration = .factory }
        let edited: [(SurfaceKind, SurfaceLayout)] = [
            (.menuBar, U.menuBarLayout([U.card(BuiltinMetrics.gpuUtilization, chart: .ring)])),
            (.popup, SurfaceLayout(surface: .popup, cards: [.singleChart(U.binding(BuiltinMetrics.memoryUtilization))])),
            (.dock, SurfaceLayout(surface: .dock, cards: [U.card(BuiltinMetrics.cpuTemperature, chart: .value)])),
        ]
        for (surface, layout) in edited {
            layoutHarness.controller.applyLayout(layout)
            XCTAssertEqual(layoutHarness.controller.currentConfiguration.layout(for: surface), layout)
        }
        let exported = try ConfigurationBackup.decoded(from: try ConfigurationBackup(settings: layoutHarness.controller.settings, configuration: try layoutHarness.pageView().currentConfiguration).encoded())
        for (surface, layout) in edited { XCTAssertEqual(exported.configuration.layout(for: surface)?.cards.map(\.id), layout.cards.map(\.id)) }
    }

    func testDeferredSettingsRebuildFlushesWhenWindowBecomesKeyOrVisible() throws {
        try U.withVisualDefaults(language: .english) {
            let h = try H(page: .edgeStrip, orderFront: true, fresh: true)
            defer { h.close() }
            XCTAssertEqual(h.window.title, "Stat3 Settings")

            @MainActor @discardableResult
            func assertDeferredSync(before: SettingsPageView, viaOcclusion: Bool = false, checkWhileHidden: (() -> Void)? = nil, mutate: (inout UserSettings) -> Void) throws -> SettingsPageView {
                h.window.orderOut(nil)
                h.sync(mutate)
                XCTAssertTrue(h.controller.pageView === before)
                checkWhileHidden?()
                WindowPresentation.present(h.window)
                if viaOcclusion { h.controller.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification, object: h.window)) }
                else { h.controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: h.window)) }
                let after = try h.pageView()
                XCTAssertFalse(after === before)
                return after
            }

            try U.withLanguage(.simplifiedChinese) {
                var current = try assertDeferredSync(before: try h.pageView(), checkWhileHidden: { XCTAssertEqual(h.window.title, "Stat3 Settings") }) { $0.language = .simplifiedChinese }
                XCTAssertEqual(h.window.title, "Stat3 \u{8BBE}\u{7F6E}")
                _ = try h.layout()
                h.assertText("\u{5C4F}\u{5E55}\u{8FB9}\u{7F18}")
                h.controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: h.window))
                XCTAssertTrue(h.controller.pageView === current)

                for (viaOcclusion, mutate) in [(true, { $0.theme = .ember }), (false, { $0.appearance = .dark })] as [(Bool, (inout UserSettings) -> Void)] {
                    current = try assertDeferredSync(before: current, viaOcclusion: viaOcclusion, mutate: mutate)
                }
                h.selectModule(.cpu)
                let toggledRowID = try XCTUnwrap(PanelCatalog.rows(for: .cpu).first?.id)
                _ = try assertDeferredSync(before: current) {
                    $0[panel: .cpu].historyWindow = .day
                    $0[panel: .cpu].hiddenRows.insert(toggledRowID)
                }
                _ = try h.layout()
                try h.assertPopup("settings.modules.duration", selected: HistoryWindow.day)
                XCTAssertEqual(try XCTUnwrap(U.buttons(in: h.content).first { $0.identifier?.rawValue == toggledRowID }).state, .off)
            }
        }
    }

    func testDisplayEnvironmentAndBackingChangesRefreshSidebarPlatesAndPreviewWithoutClobberingDrag() throws {
        try U.withVisualDefaults(appearance: .darkAqua, increaseContrast: false) {
            let h = try H(page: .menuBar, orderFront: true, fresh: true) {
                $0.isReduceTransparencyEnabled = { false }
                $0.refreshDisplayEnvironment(refreshPage: false)
                $0.update(snapshot: U.snapshot([U.series(BuiltinMetrics.cpuUtilization, 0.42)]),
                          layout: U.menuBarLayout([U.card(BuiltinMetrics.cpuUtilization), U.card(BuiltinMetrics.memoryUtilization)]))
            }
            defer { h.close() }
            let selectedSidebarButton = try XCTUnwrap(sidebarButtons(in: h.content).first { $0.layer?.borderWidth == 1 }), sidebarView = try XCTUnwrap(selectedSidebarButton.superview)
            let plate = try XCTUnwrap(U.views(of: GroupPlateView.self, in: h.content).first), preview = try XCTUnwrap(U.views(of: MenuBarPreviewView.self, in: h.content).first)
            let dragRow = try XCTUnwrap(U.views(of: DraggableListRow.self, in: h.content).first)
            let standardRim = selectedSidebarButton.layer?.borderColor, darkScrim = sidebarView.layer?.backgroundColor, initialImage = try XCTUnwrap(preview.stripImage)
            (preview.needsDisplay, plate.needsDisplay) = (false, false)

            h.controller.windowDidChangeBackingProperties(Notification(name: NSWindow.didChangeBackingPropertiesNotification, object: h.window))
            XCTAssertTrue(try XCTUnwrap(preview.stripImage) !== initialImage && preview.needsDisplay && plate.needsDisplay)

            plate.needsDisplay = false
            try U.sendWindowMouse(.leftMouseDown, to: dragRow, at: dragRow.convert(NSPoint(x: 8, y: 22), to: nil), windowNumber: h.window.windowNumber)
            XCTAssertTrue(dragRow.isDragging && h.controller.pageView?.isDraggingChecklist == true)

            DS.Color.increaseContrastOverride = true
            h.controller.refreshDisplayEnvironment()
            XCTAssertTrue(selectedSidebarButton.layer?.borderColor == U.resolvedCGColor(on: selectedSidebarButton) { DS.Color.settingsSidebarSelectedRim }
                          && selectedSidebarButton.layer?.borderColor != standardRim && plate.needsDisplay && dragRow.isDragging && dragRow.superview != nil)

            h.window.appearance = NSAppearance(named: .aqua)
            h.controller.refreshDisplayEnvironment()
            XCTAssertTrue(sidebarView.layer?.backgroundColor == U.resolvedCGColor(on: sidebarView) { DS.Color.settingsSidebarScrim } && sidebarView.layer?.backgroundColor != darkScrim)
        }
    }

    func testDockStyleSwitchAndSecondaryMetricKeepRingConfigValid() throws {
        let cpu = BuiltinMetrics.cpuUtilization.ref(), gpu = BuiltinMetrics.gpuUtilization.ref(), mem = BuiltinMetrics.memoryUtilization.ref(), temp = BuiltinMetrics.cpuTemperature.ref()
        let baseConfig = U.config(with: [SurfaceLayout(surface: .dock, cards: [.singleChart(ChartBinding(chart: .ring, metrics: [cpu], title: .localized("dock.cpu")))])])
        var writtenLayout: SurfaceLayout?
        let h = try H(settings: U.settings { $0.dockIconStyle = .ring }, page: .dock, fresh: true, trackChanges: true) {
            $0.currentConfiguration = baseConfig
            $0.onAction = { if case .updateLayout(let layout) = $0 { writtenLayout = layout } }
        }
        let styleControl = try h.segmented("settings.dock.style")
        func assertDockLayout(_ expectedMetrics: [MetricRef], chart expectedChart: ChartKind, line: UInt = #line) throws {
            let layout = try XCTUnwrap(writtenLayout, line: line)
            var config = baseConfig
            config.setLayout(layout)
            XCTAssertTrue(config.isValid && layout.cards.first?.primaryChart?.chart == expectedChart && layout.cards.first?.primaryChart?.metrics == expectedMetrics, line: line)
        }
        let steps: [(ChartKind, [MetricRef], () throws -> Void)] = [
            (.value, [cpu, mem], { try self.pickCase(DockIconStyle.dual, in: styleControl) }),
            (.value, [cpu, gpu], { try self.pickCase(DockIconMetric.gpu, in: try XCTUnwrap(h.pageView().dockSecondaryMetricPopup)) }),
            (.value, [cpu], { try self.pickCase(DockIconStyle.bars, in: styleControl) }),
            (.value, [cpu, gpu], { try self.pickCase(DockIconStyle.dual, in: styleControl) }),
            (.ring, [temp], {
                try self.pickCase(DockIconStyle.bars, in: styleControl)
                h.controller.currentConfiguration.setLayout(SurfaceLayout(surface: .dock, cards: [.singleChart(ChartBinding(chart: .ring, metrics: [cpu, gpu]))]))
                writtenLayout = nil
                try self.pickCase(DockIconMetric.temperature, in: try XCTUnwrap(h.pageView().dockMetricPopup))
            }),
        ]
        for (index, (chart, metrics, run)) in steps.enumerated() {
            writtenLayout = nil
            try run()
            try assertDockLayout(metrics, chart: chart)
            if index == 1 { XCTAssertEqual([h.written?.dockSecondaryMetric, h.controller.settings.dockSecondaryMetric], [.gpu, .gpu]) }
        }
        writtenLayout = nil
        let secondaryHarness = try H(settings: U.settings { $0.dockIconStyle = .dual }, page: .dock, fresh: true) {
            $0.currentConfiguration = baseConfig
            $0.onAction = { if case .updateLayout(let layout) = $0 { writtenLayout = layout } }
        }
        U.selectPopup(try XCTUnwrap(secondaryHarness.pageView().dockSecondaryMetricPopup), at: 1)
        try assertDockLayout([cpu, mem], chart: .value)
    }

    func testDiagnosticsRetentionGuardsNonFiniteNegativeAndHugeWindows() throws {
        let cases: [(RetentionPolicy, Int, Int, Int)] = [
            (RetentionPolicy(rawWindow: .nan, minuteWindow: .infinity, hourWindow: -86_400), 0, 0, 0),
            (RetentionPolicy(rawWindow: 1e30, minuteWindow: -.infinity, hourWindow: 7 * 86_400), Int.max, 0, 7),
        ]
        for (policy, rawH, minH, hourD) in cases {
            let h = try H(page: .diagnostics, fresh: true) { $0.historyPolicy = policy }
            h.assertText(L10n.shared.text("settings.diagnostics.retention", rawH, minH, hourD))
        }
    }

    func testEverySettingsPageGroupPlateRowsHaveNonCollapsedNonOverlappingFrames() throws {
        XCTAssertEqual(Page.allCases.count, 8)
        for language in [AppLanguage.english, .simplifiedChinese] {
            try U.withLanguage(language) {
                let h = try H(page: .overview, fresh: true) {
                    $0.currentConfiguration = .factory
                    $0.snapshot = U.panelSnapshot()
                }
                defer { h.close() }
                for page in Page.allCases {
                    h.select(page)
                    let pageView = try h.pageView()
                    U.layout(pageView)
                    let plates = U.views(of: GroupPlateView.self, in: pageView)
                    if page != .overview { XCTAssertFalse(plates.isEmpty, "\(page.rawValue) (\(language.rawValue)) should render at least one GroupPlateView") }
                    for (plateIndex, plate) in plates.enumerated() {
                        let visibleRows = plate.orderedRows.filter { !$0.isHidden }
                        XCTAssertFalse(visibleRows.isEmpty, "\(page.rawValue) plate \(plateIndex) has no visible rows")
                        var previousMaxY: CGFloat?
                        for (rowIndex, row) in visibleRows.enumerated() {
                            XCTAssertGreaterThanOrEqual(row.frame.height, 28, "\(page.rawValue) (\(language.rawValue)) plate \(plateIndex) row \(rowIndex) collapsed to height \(row.frame.height)")
                            XCTAssertGreaterThan(row.frame.width, 0, "\(page.rawValue) (\(language.rawValue)) plate \(plateIndex) row \(rowIndex) has zero width")
                            if let prev = previousMaxY {
                                XCTAssertGreaterThanOrEqual(row.frame.minY, prev - 0.5, "\(page.rawValue) (\(language.rawValue)) plate \(plateIndex) row \(rowIndex) overlaps previous row (\(row.frame.minY) < \(prev))")
                            }
                            previousMaxY = row.frame.maxY
                        }
                        if let lastMaxY = previousMaxY {
                            XCTAssertGreaterThanOrEqual(plate.bounds.height, lastMaxY - 0.5, "\(page.rawValue) (\(language.rawValue)) plate \(plateIndex) height \(plate.bounds.height) clips its rows (\(lastMaxY))")
                        }
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func text(_ key: LocalizationKey) -> String { L10n.shared.text(key) }
    private func labelTexts(in view: NSView) -> [String] { U.texts(in: view, includeButtons: false, includeEmpty: true) }
    private func pickCase<T: CaseIterable & Equatable>(_ value: T, in control: NSControl, file: StaticString = #filePath, line: UInt = #line) throws {
        let index = try XCTUnwrap(Array(T.allCases).firstIndex(of: value), file: file, line: line)
        if let popup = control as? NSPopUpButton { U.selectPopup(popup, at: index) }
        else if let seg = control as? NSSegmentedControl { U.selectSegment(seg, at: index) }
        else { XCTFail("unsupported control", file: file, line: line) }
    }
    private func buttonLabeled(_ label: String, in view: NSView, file: StaticString = #filePath, line: UInt = #line) throws -> NSButton {
        try XCTUnwrap(U.buttons(in: view).first { $0.accessibilityLabel() == label }, file: file, line: line)
    }
    private func sidebarButtons(in view: NSView) -> [NSButton] { U.buttons(in: view).filter(hasSidebarAncestor) }
    private func hasSidebarAncestor(_ view: NSView) -> Bool { sequence(first: view, next: \.superview).dropFirst().contains { ($0 as? NSVisualEffectView)?.material == .sidebar } }
    private func assertRebuiltSwitchFocus(_ target: NSSwitch, in window: NSWindow, file: StaticString = #filePath, line: UInt = #line,
                                          rebuild: () throws -> Void) throws -> (focused: NSSwitch, place: NSRect) {
        let place = target.convert(target.bounds, to: nil), action = target.action
        window.makeFirstResponder(target)
        try rebuild()
        let focused = try XCTUnwrap(window.firstResponder as? NSSwitch, file: file, line: line)
        XCTAssertTrue(focused !== target && focused.action == action, file: file, line: line)
        return (focused, place)
    }
    private func adoptedSettings(prefix: String, settings: UserSettings = .factory, page: Page = .diagnostics,
                                 onPageChange: ((Page) -> Void)? = nil) throws -> (session: ConfigurationSession, presenter: SurfacePresenter, controller: SettingsWindowController, window: NSWindow) {
        let (session, presenter) = try U.presenter(prefix: prefix, in: self)
        let controller = SettingsWindowController(settings: settings, initialPage: page, onChange: { _ in })
        controller.onAction = { if case .selectPage(let page) = $0 { onPageChange?(page) } }
        presenter.adopt(controller)
        return (session, presenter, controller, try XCTUnwrap(controller.window))
    }
    private func assertNonEmptyControlLabels(_ groups: [(String, [String])], kind: String) -> Int {
        for (scope, labels) in groups { for label in labels { XCTAssertFalse(label.isEmpty, "the \(scope) has a \(kind) with no spoken name") } }
        return groups.reduce(0) { $0 + $1.1.count }
    }
    private func backupTestSettings(chartStyle: ChartStyle = UserSettings.factory.chartStyle, sampleInterval: SampleInterval = UserSettings.factory.sampleInterval) -> UserSettings {
        U.settings { ($0.theme, $0.chartStyle, $0.temperatureUnit, $0.sampleInterval, $0.collectionPaused, $0.menuBarMonochrome) = (.monochrome, chartStyle, .fahrenheit, sampleInterval, true, true) }
    }
    private func backupFields(_ s: UserSettings) -> [String] { ["\(s.theme)", "\(s.chartStyle)", "\(s.temperatureUnit)", "\(s.sampleInterval)", "\(s.collectionPaused)", "\(s.menuBarMonochrome)"] }
}
