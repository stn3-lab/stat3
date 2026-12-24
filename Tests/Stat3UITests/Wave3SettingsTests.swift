import AppKit
import XCTest
import Stat3Charts
@testable import Stat3Model
import Stat3Sources
import Stat3Store
@testable import Stat3UI

@MainActor
final class Wave3SettingsTests: XCTestCase {
    private typealias U = UITestSupport
    private typealias H = SettingsTestHarness

    // MARK: - Pages, Defaults & Backup

    func testPagesMetadataDefaultsAndBackupRoundTrip() throws {
        XCTAssertEqual(SettingsWindowController.Page.allCases, [.overview, .menuBar, .popup, .edgeStrip, .dock, .modules, .diagnostics, .general])
        XCTAssertEqual([L10n.shared.text(SettingsWindowController.Page.diagnostics.titleKey), L10n.shared.text(SettingsWindowController.Page.general.titleKey)],
                       ["Sources & Diagnostics", "General & Appearance"])
        XCTAssertTrue(try !UserSettings.factory.menuBarMonochrome && !U.decode(UserSettings.self, "{}").menuBarMonochrome)

        let data = try ConfigurationBackup(settings: U.settings { ($0.theme, $0.menuBarMonochrome) = (.monochrome, true) }, configuration: .factory).encoded()
        let decoded = try ConfigurationBackup.decoded(from: data)
        XCTAssertTrue(decoded.settings.theme == .monochrome && decoded.settings.menuBarMonochrome)
        XCTAssertThrowsError(try ConfigurationBackup.decoded(from: Data("not json".utf8)))

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["version"] = 999
        XCTAssertThrowsError(try ConfigurationBackup.decoded(from: try JSONSerialization.data(withJSONObject: object))) {
            XCTAssertEqual($0 as? ConfigurationBackupError, .invalid)
        }
    }

    func testSettingsPagesDefaultControlsAndSections() throws {
        let h = try H(page: .overview, trackChanges: true)
        defer { h.close() }
        let card = try XCTUnwrap(U.views(of: SettingsOverviewCard.self, in: h.content).first), cardToggle = try XCTUnwrap(U.switches(in: card).first)
        XCTAssertTrue(card.hitTest(NSPoint(x: card.frame.midX, y: card.frame.minY + 40)) === card
                      && card.hitTest(cardToggle.convert(NSPoint(x: cardToggle.bounds.midX, y: cardToggle.bounds.midY), to: card.superview)) === cardToggle)

        h.select(.menuBar)
        XCTAssertEqual(try h.popup("settings.spacing").itemTitles, MenuBarSpacing.allCases.map { L10n.shared.text($0.titleKey) })
        try h.assertSwitch("settings.row.monochromeMenuBar", .off)

        h.select(.popup)
        try h.assertSwitch("settings.display", .on)
        try h.setSwitch("settings.display", .off)
        XCTAssertEqual(h.written?.popupEnabled, false)

        h.select(.modules)
        let moduleTitles = U.navigationButtons(in: h.content).compactMap { $0.accessibilityLabel() }
        XCTAssertTrue(moduleTitles.contains(L10n.shared.text("module.sensors.title")) && moduleTitles.count == 7)

        h.select(.general)
        for key: LocalizationKey in ["settings.group.appearance", "settings.group.units", "settings.group.general",
                                     "settings.group.configuration", "settings.group.about", "settings.row.launchAtLogin", "settings.units.note"] {
            h.assertKey(key, includeButtons: true, key.rawValue)
        }
        try H(settings: U.settings(for: .network) { $0.showsPublicIP = false }, module: .network).assertKey("settings.modules.hint.publicIP", includeButtons: true)
    }

    // MARK: - Modules, Filtering, Dragging & Popover

    func testInterfaceCatalogFilteringAndLastRowProtection() throws {
        let h = try H(module: .network, trackChanges: true) { $0.update(snapshot: U.networkInterfacesSnapshot(), layout: nil) }
        h.assertText("Wi-Fi", includeButtons: true)
        h.assertText("Thunderbolt", present: false, includeButtons: true)
        XCTAssertNotNil(U.buttonTitled("settings.modules.filter.selectAll", in: h.content))

        try h.setSearch("NoMatch")
        XCTAssertEqual(h.writeCount, 0)
        h.assertText("Wi-Fi", present: false, includeButtons: true)

        try h.setSearch("")
        try h.setSwitch("settings.modules.filter.showAll", .on)
        XCTAssertEqual(h.writeCount, 0)
        h.assertText("Thunderbolt", includeButtons: true)

        let allRows = PanelCatalog.rows(for: .cpu, sensorModel: nil), kept = try XCTUnwrap(allRows.first)
        let cpu = try H(settings: U.settings(for: .cpu) { $0.hiddenRows = Set(allRows.dropFirst().map(\.id)) }, module: .cpu, fresh: true, trackChanges: true)
        let lastCheckbox = try XCTUnwrap(U.buttons(in: cpu.content).first { $0.identifier?.rawValue == kept.id })
        XCTAssertTrue(lastCheckbox.state == .on && !lastCheckbox.isEnabled)
        lastCheckbox.state = .off
        U.trigger(lastCheckbox)
        XCTAssertTrue(cpu.writeCount == 0 && lastCheckbox.state == .on)
    }

    func testMetricPickerPopoverAndChartStyleSingleRepaint() throws {
        let h = try H(page: .menuBar, orderFront: true, fresh: true) {
            $0.update(snapshot: U.snapshot([U.series(BuiltinMetrics.cpuUtilization, 0.42)]), layout: Configuration.factory.layout(for: .menuBar))
        }
        defer { h.close() }
        let pageView = try h.pageView()
        func openPicker() throws -> NSPopover {
            pageView.presentMetricMenu(from: try h.button("settings.menubar.add"), surface: .menuBar, chart: .sparkline)
            return try XCTUnwrap(pageView.metricPickerPopover)
        }
        let first = try openPicker(), second = try openPicker()
        XCTAssertTrue(first !== second && !first.isShown)
        h.select(.general)
        XCTAssertTrue(pageView.metricPickerPopover == nil && !second.isShown)
        h.select(.menuBar)
        let third = try openPicker()
        h.window.close()
        XCTAssertTrue(!third.isShown && pageView.metricPickerPopover == nil)

        let saved = (DS.onThemeChange, DS.onChartStyleChange)
        defer { (DS.onThemeChange, DS.onChartStyleChange) = saved }
        try U.withVisualDefaults(theme: .aurora, chartStyle: .fineTicks) {
            try U.withSettingsApp(prefix: "stat3-chartstyle", page: .general, in: self) { app, _, settingsPage in
                let control = try XCTUnwrap(U.segmentedLabeled("settings.chartStyle", in: settingsPage)), before = app.surfaces.themeApplyCount
                U.selectSegment(control, at: try XCTUnwrap(ChartStyle.allCases.firstIndex(of: .pixelMatrix)))
                XCTAssertTrue(DS.chartStyle == .pixelMatrix && app.surfaces.themeApplyCount == before + 1)
            }
        }
    }

    func testFilteredCatalogReorderPreservesHiddenAndInactiveOrder() throws {
        let snapshot = AppSnapshot(network: NetworkDetails(interfaces: [
            U.iface("en0", service: "Wi-Fi", ip: "192.168.1.20"), U.iface("en1", service: "Ethernet", ip: "192.168.1.21"),
            U.iface("en8", service: "Bridge", up: false), U.iface("en9", service: "Thunderbolt", up: false),
        ], location: nil))
        let h = try H(settings: U.settings(for: .network) { $0.interfaceOrder = ["en9", "en0", "en8", "en1"] },
                      module: .network, orderFront: true, fresh: true, trackChanges: true) { $0.update(snapshot: snapshot, layout: nil) }
        defer { h.close() }
        func drag(_ ids: Set<String>, expected: [String], from: Int, to: Int, toY: CGFloat, into order: [String]) throws {
            let list = U.views(of: DraggableListRow.self, in: h.content).filter { ids.contains($0.rowID) }.sorted { $0.frame.minY < $1.frame.minY }
            XCTAssertEqual(list.map(\.rowID), expected)
            try U.dragInWindow(list[from], from: list[from].convert(NSPoint(x: 8, y: 12), to: nil),
                               to: list[to].convert(NSPoint(x: 8, y: toY), to: nil), windowNumber: h.window.windowNumber)
            XCTAssertEqual(h.written?.panelSettings(for: .network).interfaceOrder, order)
        }
        try drag(["en0", "en1"], expected: ["en0", "en1"], from: 0, to: 1, toY: 20, into: ["en9", "en1", "en8", "en0"])
        try h.setSwitch("settings.modules.filter.showAll", .on)
        try h.setSearch("r")
        try drag(["en0", "en1", "en8", "en9"], expected: ["en1", "en9", "en8"], from: 2, to: 0, toY: 4, into: ["en8", "en1", "en9", "en0"])
    }

    func testDraggableListRowAndFlippedStackViewGuards() throws {
        let host = FlippedLeafView(frame: NSRect(x: 0, y: 0, width: 240, height: 88)), row = DraggableListRow(frame: NSRect(x: 0, y: 0, width: 240, height: 44))
        row.gripZone = 24
        host.addSubview(row)
        let window = U.hostWindow(for: host, defer: false)
        defer { window.close() }
        var (dragCount, dropCount) = (0, 0)
        (row.onDrag, row.onDrop) = ({ _, _ in dragCount += 1 }, { dropCount += 1 })
        let grip = row.convert(NSPoint(x: 8, y: 22), to: nil)
        func mouse(_ type: NSEvent.EventType) throws { try U.sendWindowMouse(type, to: row, at: grip, windowNumber: window.windowNumber) }

        try mouse(.leftMouseDown)
        XCTAssertTrue(row.isDragging)
        try mouse(.leftMouseUp)
        XCTAssertTrue(!row.isDragging && dragCount == 0 && dropCount == 0)

        try mouse(.leftMouseDown)
        row.removeFromSuperview()
        XCTAssertFalse(row.isDragging)
        try mouse(.leftMouseUp)
        XCTAssertEqual(dropCount, 0)

        let (a, b, c) = (NSView(), NSView(), NSView()), stack = FlippedStackView.vertical(views: [a, b, c])
        for (view, y, h, limit) in [
            (a, CGFloat.nan, 24, nil), (a, .infinity, 24, nil), (a, -.infinity, 24, nil),
            (a, 48, 0, nil), (a, 48, -24, nil), (a, 48, .nan, nil), (a, 48, .infinity, nil), (b, 0, 24, 0), (b, 0, 24, -3),
        ] as [(NSView, CGFloat, CGFloat, Int?)] { XCTAssertFalse(stack.moveArrangedSubview(view, toY: y, rowHeight: h, limit: limit)) }
        XCTAssertTrue(stack.arrangedSubviews == [a, b, c]
                      && stack.moveArrangedSubview(a, toY: 500, rowHeight: 24, limit: 99) && stack.arrangedSubviews == [b, c, a]
                      && stack.moveArrangedSubview(b, toY: .greatestFiniteMagnitude, rowHeight: 24) && stack.arrangedSubviews == [c, a, b])
    }

    // MARK: - Diagnostics, Launch at Login, Monochrome & Localization Polish

    func testDiagnosticsDeclarationsHistoryAndHomeAbbreviation() throws {
        let home = NSHomeDirectory()
        var cleared = false
        let h = try H(page: .diagnostics) {
            ($0.declarationsDirectory, $0.historyDatabasePath, $0.historyDatabaseSize) = (
                URL(fileURLWithPath: "\(home)/Library/Application Support/Stat3/declarations"),
                "\(home)/Library/Application Support/Stat3/history.sqlite", 2048
            )
            $0.onAction = { if case .clearHistory = $0 { cleared = true } }
        }
        for key: LocalizationKey in ["settings.diagnostics.declarations.folder", "settings.diagnostics.history"] { h.assertKey(key, includeButtons: true) }
        h.assertText("~/Library/Application Support/Stat3", joined: true)
        h.assertText(home, joined: true, present: false)

        let clear = try h.button("settings.diagnostics.history.clear")
        XCTAssertTrue(clear.isEnabled)
        clear.performClick(nil)
        XCTAssertTrue(cleared && U.buttons(in: h.content).count { $0.title == L10n.shared.text("settings.diagnostics.reveal") } == 2)
    }

    func testDestructiveResetAndClearHistoryConfirmationsCancelAndConfirm() throws {
        // 1. Reset… on General page: Cancel aborts, Confirm executes.
        var resetCount = 0, received: [DestructiveConfirmation] = [], shouldConfirm = false
        let general = try H(page: .general, fresh: true) {
            $0.onAction = { if case .resetConfiguration = $0 { resetCount += 1 } }
            $0.confirmDestructiveAction = { confirmation, _, reply in
                received.append(confirmation)
                reply(shouldConfirm)
            }
        }
        defer { general.close() }
        try general.click("settings.configuration.reset")
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received[0].title, L10n.shared.text("settings.configuration.reset.confirmTitle"))
        XCTAssertEqual(resetCount, 0, "Cancelling Reset… must not reset configuration")

        shouldConfirm = true
        try general.click("settings.configuration.reset")
        XCTAssertEqual(resetCount, 1, "Confirming Reset… must execute reset")

        // 2. Clear History on Diagnostics page: Cancel aborts, Confirm executes.
        var clearCount = 0
        shouldConfirm = false
        received.removeAll()
        let diagnostics = try H(page: .diagnostics, fresh: true) {
            $0.historyDatabasePath = "/tmp/stat3-confirm-history.sqlite"
            $0.onAction = { if case .clearHistory = $0 { clearCount += 1 } }
            $0.confirmDestructiveAction = { confirmation, _, reply in
                received.append(confirmation)
                reply(shouldConfirm)
            }
        }
        defer { diagnostics.close() }
        try diagnostics.click("settings.diagnostics.history.clear")
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(received[0].title, L10n.shared.text("settings.diagnostics.history.clear.confirmTitle"))
        XCTAssertEqual(clearCount, 0, "Cancelling Clear History must not clear history")

        shouldConfirm = true
        try diagnostics.click("settings.diagnostics.history.clear")
        XCTAssertEqual(clearCount, 1, "Confirming Clear History must clear history")

        // 3. Confirmation sheet buttons wire Cancel -> false and Destructive -> true, and sheet deallocates cleanly after completion.
        var results: [Bool] = []
        weak var weakSheet: NSPanel?
        try autoreleasepool {
            weak var sheetRef: NSPanel?
            let sheet = SettingsPageView.makeConfirmationSheet(received[0]) { confirmed in
                results.append(confirmed)
                sheetRef?.orderOut(nil)
            }
            (weakSheet, sheetRef) = (sheet, sheet)
            let sheetContent = try XCTUnwrap(sheet.contentView)
            try XCTUnwrap(U.buttons(in: sheetContent).first { $0.accessibilityIdentifier() == "settings.confirm.cancel" }).performClick(nil)
            try XCTUnwrap(U.buttons(in: sheetContent).first { $0.accessibilityIdentifier() == "settings.confirm.destructive" }).performClick(nil)
        }
        XCTAssertEqual(results, [false, true])
        XCTAssertNil(weakSheet, "Confirmation sheet must deallocate after completion")

        // 4. Stacked GroupPlateViews keep a 12pt gap, mode popups widen to 128pt, and catalog filter fits 768pt min width.
        let diagPlates = U.views(of: GroupPlateView.self, in: diagnostics.content).sorted { $0.frame.minY < $1.frame.minY }
        XCTAssertGreaterThanOrEqual(diagPlates.count, 3)
        let stackedGap = diagPlates[diagPlates.count - 1].frame.minY - diagPlates[diagPlates.count - 2].frame.maxY
        XCTAssertEqual(stackedGap, 12, accuracy: 0.5)

        let menuBar = try H(page: .menuBar, fresh: true) { $0.update(snapshot: .empty, layout: Configuration.factory.layout(for: .menuBar)) }
        defer { menuBar.close() }
        let slotPopup = try XCTUnwrap(U.views(of: SurfaceSlotRow.self, in: menuBar.content).first.flatMap { U.popups(in: $0).first })
        XCTAssertEqual(slotPopup.frame.width, 128, accuracy: 1)

        let minWidthModules = try H(module: .network, fresh: true) { $0.update(snapshot: U.networkInterfacesSnapshot(), layout: nil) }
        defer { minWidthModules.close() }
        minWidthModules.window.setFrame(NSRect(x: 0, y: 0, width: 768, height: 640), display: false)
        _ = try minWidthModules.layout()
        let filterSearch = try XCTUnwrap(U.controls(of: NSSearchField.self, in: minWidthModules.content).first)
        let selectNone = try minWidthModules.button("settings.modules.filter.selectNone")
        let row = try XCTUnwrap(filterSearch.superview)
        XCTAssertTrue(filterSearch.frame.width >= 110 && filterSearch.frame.width <= 220
                      && selectNone.convert(selectNone.bounds, to: row).maxX <= row.bounds.maxX + 0.5)
    }

    func testLaunchAtLoginServiceApprovalErrorAndStatusTransitions() throws {
        let stub = U.FakeLoginItemService(), h = try H(page: .general, fresh: true) { $0.loginItemService = stub }
        defer { h.close() }
        func setStatus(_ status: LoginItemStatus) {
            stub.status = status
            h.controller.refreshInPlace()
            h.content.layoutSubtreeIfNeeded()
        }

        try h.assertSwitch("settings.row.launchAtLogin", .off)
        try h.setSwitch("settings.row.launchAtLogin", .on)
        XCTAssertTrue(stub.isEnabled)

        setStatus(.requiresApproval)
        try h.assertSwitch("settings.row.launchAtLogin", .off)
        h.assertKey("settings.row.launchAtLogin.requiresApproval", includeButtons: true)
        try h.click("settings.row.launchAtLogin.openSettings")
        XCTAssertEqual(stub.openSettingsCalls, 1)

        setStatus(.enabled)
        try h.assertSwitch("settings.row.launchAtLogin", .on)
        XCTAssertNil(U.buttonTitled("settings.row.launchAtLogin.openSettings", in: h.content))
        h.assertKey("settings.row.launchAtLogin.note", includeButtons: true)

        setStatus(.notRegistered)
        let failure = NSError(domain: "Stat3Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Operation not permitted"])
        let expectedError = L10n.shared.text("settings.row.launchAtLogin.failed", "Operation not permitted"), toggle = try h.switchControl("settings.row.launchAtLogin")
        for (error, target, expectedState, showsError) in [(failure as Error?, NSControl.StateValue.on, NSControl.StateValue.off, true), (nil, .on, .on, false), (failure, .off, .on, true)] {
            stub.nextError = error
            U.setSwitch(toggle, target)
            h.content.layoutSubtreeIfNeeded()
            XCTAssertEqual(toggle.state, expectedState)
            h.assertText(expectedError, present: showsError, includeButtons: true)
        }
        XCTAssertEqual(stub.status, .enabled)
        setStatus(.notRegistered)
        XCTAssertEqual(toggle.state, .off)
        h.assertText(expectedError, present: false, includeButtons: true)

        for (status, enabled, expected) in [
            (LoginItemStatus.notFound, false, [0, 0]), (.notRegistered, false, [0, 0]), (.enabled, false, [0, 1]), (.requiresApproval, false, [0, 1]), (.enabled, true, [0, 0]),
        ] {
            var counts = [0, 0]
            status.apply(enabled: enabled, register: { counts[0] += 1 }, unregister: { counts[1] += 1 })
            XCTAssertEqual(counts, expected)
        }
        XCTAssertThrowsError(try LoginItemStatus.notFound.apply(enabled: true, register: { throw NSError(domain: "Stat3Test", code: 2) }, unregister: {})) {
            XCTAssertEqual(($0 as NSError).code, 2)
        }
    }

    func testMonochromeMenuBarAndNetworkStatusRenderNeutralInk() throws {
        let cpuSnap = U.snapshot([U.series(BuiltinMetrics.cpuUtilization, 0.42, resource: "host", pointCount: 2)], hostResource: "host")
        let cpuCard = U.card(BuiltinMetrics.cpuUtilization, chart: .bars)
        let coloured = try XCTUnwrap(MenuBarStrip.image(cards: [cpuCard], snapshot: cpuSnap))
        let monoCPU = try XCTUnwrap(MenuBarStrip.image(cards: [cpuCard], snapshot: cpuSnap, monochrome: true))
        XCTAssertNotEqual(pixels(of: coloured).map { "\($0.0),\($0.1),\($0.2)" }, pixels(of: monoCPU).map { "\($0.0),\($0.1),\($0.2)" })
        assertNeutralInk(monoCPU)

        let netSnap = U.snapshot([U.series(BuiltinMetrics.networkIO, 1_000, resource: "host")], hostResource: "host",
                                 network: U.networkInterfacesSnapshot(includeInactive: false).network)
        let netCard = U.card(BuiltinMetrics.networkIO)
        let monoNet = try XCTUnwrap(MenuBarStrip.image(cards: [netCard], modes: [netCard.id.uuidString: .networkStatus], snapshot: netSnap, monochrome: true))
        assertNeutralInk(monoNet, requireNonEmpty: true, message: "monochrome has no tinted network dot")
    }

    func testConfigurationSubtitleLayoutWrappingAndLocalizedUnavailableDuration() throws {
        let shortPolicy = Stat3Store.RetentionPolicy(rawWindow: 600, minuteWindow: 600, hourWindow: 600)
        for (language, expectedOpen, forbiddenOpen) in [(AppLanguage.english, " (", "\u{FF08}"), (.simplifiedChinese, "\u{FF08}", " (")] {
            try U.withLanguage(language) {
                let general = try H(page: .general), fields = U.views(of: NSTextField.self, in: general.content)
                let note = L10n.shared.text("settings.configuration.note")
                let titleField = try XCTUnwrap(fields.first { $0.stringValue == L10n.shared.text("settings.configuration.title") })
                let subtitle = try XCTUnwrap(fields.first { $0.stringValue == note })
                let exportButton = try XCTUnwrap(U.buttons(in: general.content).first { $0.title == L10n.shared.text("settings.configuration.export") && !$0.isHidden })
                let row = try XCTUnwrap(subtitle.superview), exportFrame = row.convert(exportButton.bounds, from: exportButton)
                let singleLine = ceil((note as NSString).size(withAttributes: [.font: subtitle.font ?? DS.Font.note]).width)
                let measured = subtitle.sizeThatFits(NSSize(width: subtitle.frame.width, height: .greatestFiniteMagnitude))

                XCTAssertTrue(subtitle.frame.maxX < exportFrame.minX && titleField.frame.maxX < exportFrame.minX
                              && subtitle.lineBreakMode == .byWordWrapping && subtitle.frame.height >= ceil(measured.height)
                              && row.frame.height == 64 && subtitle.frame.maxY <= row.bounds.maxY, "\(language)")
                if singleLine > subtitle.frame.width { XCTAssertGreaterThan(measured.height, 14, "\(language)") }

                let cpu = try H(module: .cpu) { $0.historyPolicy = shortPolicy }
                let unavailable = try cpu.popup("settings.modules.duration").itemTitles.filter { $0.contains(L10n.shared.text("history.window.unavailable")) }
                XCTAssertFalse(unavailable.isEmpty)
                for title in unavailable { XCTAssertTrue(title.contains(expectedOpen) && !title.contains(forbiddenOpen), "\(language): \(title)") }
            }
        }
    }

    // MARK: - Helpers

    private func assertNeutralInk(_ image: NSImage, requireNonEmpty: Bool = false, message: String = "",
                                  file: StaticString = #filePath, line: UInt = #line) {
        let drawn = pixels(of: image)
        if requireNonEmpty { XCTAssertFalse(drawn.isEmpty, file: file, line: line) }
        XCTAssertTrue(drawn.allSatisfy { abs($0.0 - $0.1) <= 2 && abs($0.1 - $0.2) <= 2 }, message, file: file, line: line)
    }
    private func pixels(of image: NSImage, limit: Int = 400) -> [(Int, Int, Int)] {
        guard let bitmap = try? U.bitmap(image) else { return [] }
        return stride(from: 0, to: bitmap.pixelsHigh, by: 2).flatMap { y in
            stride(from: 0, to: bitmap.pixelsWide, by: 2).compactMap { x -> (Int, Int, Int)? in
                guard let c = bitmap.colorAt(x: x, y: y), c.alphaComponent > 0.5, let s = c.usingColorSpace(.sRGB) else { return nil }
                return (Int((s.redComponent * 255).rounded()), Int((s.greenComponent * 255).rounded()), Int((s.blueComponent * 255).rounded()))
            }
        }.prefix(limit).map { $0 }
    }
}
