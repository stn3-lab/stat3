import AppKit
import XCTest
@testable import Stat3UI
import Stat3Charts
import Stat3Model
import Stat3Sources

/// The two-level popup: the navigation mode setting, the docked dual-column behaviour and the
/// single-window drill-down. Neither mode ever creates a third floating window.
@MainActor
final class PopupNavigationTests: XCTestCase {
    private typealias U = UITestSupport
    private let now = U.referenceDate
    private var openControllers: [PopupController] = []
    private var panelSnap: AppSnapshot { U.panelSnapshot(at: now) }
    private var sampleProcs: [ProcessSample] { U.sampleProcesses() }

    override func tearDown() async throws {
        openControllers.forEach { $0.close() }
        openControllers.removeAll()
        try await super.tearDown()
    }

    private func singleCardPopup(_ module: PopupModule) -> SurfaceLayout { U.popupLayout(modules: [module]) }
    private func makeController(mode: PopupNavigationMode = .dualColumn, layout: SurfaceLayout? = nil, snapshot: AppSnapshot = .empty,
                                retryDelay: TimeInterval? = nil, now: (() -> TimeInterval)? = nil, show: Bool = false,
                                processProvider: (@MainActor () async -> [ProcessSample]?)? = nil,
                                historyProvider: (@MainActor ([MetricRef], HistoryWindow) async -> ChartReading)? = nil) -> PopupController {
        let controller = PopupController()
        if let retryDelay { controller.panels.warmUpRetryDelay = retryDelay }
        if let now { controller.now = now }
        controller.setNavigationMode(mode)
        (controller.dataSource.processes, controller.dataSource.history) = (processProvider, historyProvider)
        if let layout { show ? controller.show(layout: layout, snapshot: snapshot, button: nil) : controller.present(layout: layout, snapshot: snapshot) }
        openControllers.append(controller)
        return controller
    }

    // MARK: - Setting & navigation modes

    func testNavigationModeSettingsDecodeRoundTripAndRenderOnPopupPage() throws {
        XCTAssertEqual([try U.decode(UserSettings.self, "{}").popupNavigationMode, try U.decode(UserSettings.self, #"{"popupNavigationMode":"tripleWindow"}"#).popupNavigationMode,
                        try U.roundTrip(U.settings { $0.popupNavigationMode = .singleWindow }).popupNavigationMode], [.dualColumn, .dualColumn, .singleWindow])
        let (_, content) = try U.settingsWindow(page: .popup), control = try XCTUnwrap(U.segmentedLabeled("settings.popup.navigation", in: content))
        XCTAssertEqual(control.segmentCount, 2)
        XCTAssertEqual(control.selectedSegment, 0)
        XCTAssertEqual([control.label(forSegment: 0), control.label(forSegment: 1)], [PopupNavigationMode.dualColumn, .singleWindow].map { Optional(L10n.shared.text($0.titleKey)) })
    }

    func testClickingACardLocksTheDockedDetailAndClickingAgainClosesIt() {
        let controller = makeController(layout: singleCardPopup(.cpu))
        controller.clickCard(0)
        XCTAssertTrue(controller.panels.lockedModule == .cpu && controller.selectedCardIndex == 0 && controller.panels.hasSecondary && controller.drilldown == nil)
        controller.clickCard(0)
        XCTAssertTrue(controller.panels.lockedModule == nil && controller.selectedCardIndex == nil && !controller.panels.hasSecondary)
    }

    func testEscapeReleasesTheDockedLockBeforeClosingThePopup() {
        let controller = makeController(layout: singleCardPopup(.cpu))
        controller.clickCard(0)
        XCTAssertTrue(controller.panels.hasSecondary && controller.escape() && !controller.panels.hasSecondary && controller.selectedCardIndex == nil)
    }

    func testEscapeReturnsTheDrillDownToTheOverview() {
        let controller = makeController(mode: .singleWindow, layout: singleCardPopup(.cpu))
        controller.clickCard(0)
        XCTAssertTrue(controller.escape() && controller.drilledModule == nil && controller.drilldown == nil)
    }

    func testDiskSettingsUpdateRefreshesOpenPopupImmediately() throws {
        let snap = U.diskSnapshot(at: now), layout = SurfaceLayout(surface: .popup, cards: [BuiltinCards.disk()])
        var diskSettings = ModulePanelSettings.default(for: .disk)
        let controller = makeController(layout: layout, snapshot: snap, show: true)
        controller.dataSource.moduleSettings = { $0 == .disk ? diskSettings : .default(for: $0) }
        let volumeList = try XCTUnwrap(U.views(of: VolumeListLeafView.self, in: try XCTUnwrap(controller.content)).first)
        XCTAssertEqual(volumeList.rowNames, ["Macintosh HD", "docking"])

        diskSettings.volumeOrder = ["/Volumes/docking", "/"]
        controller.update(snap)
        XCTAssertEqual(volumeList.rowNames, ["docking", "Macintosh HD"])

        diskSettings.hiddenVolumes = ["/Volumes/docking"]
        controller.update(snap)
        XCTAssertEqual(volumeList.rowNames, ["Macintosh HD"])

        let (session, presenter) = try U.presenter(prefix: "stat3-disk-live", in: self)
        defer { presenter.closeAll() }
        presenter.popup.dataSource.moduleSettings = { session.settings.panelSettings(for: $0) }
        presenter.popup.show(layout: layout, snapshot: snap, button: nil)
        let presenterVolumes = try XCTUnwrap(U.views(of: VolumeListLeafView.self, in: try XCTUnwrap(presenter.popup.content)).first)
        XCTAssertEqual(presenterVolumes.rowNames, ["Macintosh HD", "docking"])

        session.updateSettings {
            var panel = $0.panelSettings(for: .disk)
            panel.hiddenVolumes = ["/"]
            $0.setPanelSettings(panel, for: .disk)
        }
        presenter.applySettings(snap)
        XCTAssertEqual(presenterVolumes.rowNames, ["docking"])
    }

    func testSwitchingSecondaryPanelCancelsPriorPanelTrendQuery() async throws {
        var started = 0, firstCancelled = false, firstTaskNilBeforeSecondStart = false, firstView: ModulePanelView?
        let controller = makeController(layout: U.popupLayout(modules: [.cpu, .memory]), snapshot: panelSnap, historyProvider: { _, _ in
            started += 1
            if started == 2 { firstTaskNilBeforeSecondStart = firstView?.trendFetcher.task == nil }
            if started == 1 {
                try? await Task.sleep(for: .seconds(5))
                firstCancelled = Task.isCancelled
            }
            return ChartReading()
        })
        controller.hoverCard(0)
        let initialView = try XCTUnwrap(controller.panels.secondaryView), tokenBefore = initialView.trendFetcher.token
        firstView = initialView
        XCTAssertNotNil(initialView.trendFetcher.task)
        await assertEventually(timeout: 1.0) { started == 1 }
        controller.hoverCard(1)
        XCTAssertTrue(initialView.trendFetcher.task == nil && initialView.trendFetcher.token > tokenBefore && controller.panels.secondaryView !== initialView)
        await assertEventually(timeout: 1.0) { firstCancelled && started >= 2 }
        XCTAssertTrue(firstCancelled && firstTaskNilBeforeSecondStart)
    }

    func testSingleWindowDrillDownBackButtonAndCardClicks() throws {
        let controller = makeController(mode: .singleWindow, layout: singleCardPopup(.cpu))
        controller.clickCard(0)
        XCTAssertTrue(controller.drilledModule == .cpu && controller.drilldown != nil && !controller.panels.hasSecondary)
        controller.setNavigationMode(.dualColumn)
        XCTAssertTrue(controller.navigationMode == .dualColumn && controller.drilledModule == nil)

        let panel = U.modulePanel(.cpu, showsTrendViewport: true), drill = PopupDrilldownView(title: "CPU", panel: panel)
        var backed = false
        drill.onBack = { backed = true }
        drill.frame = NSRect(origin: .zero, size: drill.contentSize)
        drill.layoutSubtreeIfNeeded()
        let back = try XCTUnwrap(U.buttons(in: drill).first)
        back.performClick(nil)
        XCTAssertTrue([back.title, back.accessibilityLabel()] == [L10n.shared.text("popup.nav.back"), L10n.shared.text("popup.nav.back")]
                      && backed && drill.contentSize == NSSize(width: max(DS.Metrics.popupDetailWidth, panel.preferredSize.width), height: DS.Metrics.popupNavHeaderHeight + panel.preferredSize.height))

        let (content, window) = U.hostedPopupContent(1)
        var clicks: [Int] = []
        content.onClickCard = { clicks.append($0) }
        let frame = try XCTUnwrap(content.cardFrames[0])
        U.click(content, at: NSPoint(x: frame.midX, y: frame.midY), window: window)
        XCTAssertEqual(clicks, [0])

        let (editing, editWindow) = U.hostedPopupContent(2, isEditing: true)
        var selected: [Int] = [], moved: [(Int, Int)] = [], transferred: [(Int, SurfaceKind)] = []
        (editing.dropTargetAt, editing.onSelectCard, editing.onMove, editing.onMoveToSurface) = ({ _, _ in .menuBar }, { selected.append($0) }, { moved.append(($0, $1)) }, { transferred.append(($0, $1)) })
        let card0 = try XCTUnwrap(editing.cardFrames[0]), card1 = try XCTUnwrap(editing.cardFrames[1]), start = NSPoint(x: card0.midX, y: card0.midY)
        U.drag(editing, from: start, to: NSPoint(x: start.x + 1.5, y: start.y + 1.5), window: editWindow)
        XCTAssertTrue(selected == [0] && moved.isEmpty && transferred.isEmpty, "sub-3pt pointer jitter must still select the card")
        editing.dropTargetAt = nil
        U.drag(editing, from: start, to: NSPoint(x: card1.midX, y: card1.maxY - 2), window: editWindow)
        XCTAssertTrue(selected == [0] && !moved.isEmpty, "crossing the 3pt threshold starts a drag instead of selecting")
    }

    func testExternalOTLPCardOpensGenericHistoryDrilldownAndThrottlesDayAndWeekRequeries() async throws {
        let card = Card.singleChart(ChartBinding(chart: .value, metrics: [U.otlpRef("ai.tokens.rate")], title: .literal("Tokens/s"))), layout = SurfaceLayout(surface: .popup, cards: [card])
        XCTAssertNil(PopupModule.of(card.primaryChart!))
        for mode in [PopupNavigationMode.dualColumn, .singleWindow] {
            let controller = makeController(mode: mode, layout: layout, snapshot: U.otlpTokenSnapshot(value: 42.5, at: now, includePrior: true))
            controller.clickCard(0)
            let historyView = try XCTUnwrap(controller.drilldown?.historyView)
            XCTAssertTrue(controller.drilledModule == nil && !controller.panels.hasSecondary && historyView.showsHeaderReading && historyView.reading.series.count == 1
                          && [controller.drilldown?.title, historyView.title, historyView.headerReadingText] == ["Tokens/s", "Tokens/s", "42.5"])
            controller.update(U.otlpTokenSnapshot(value: 88.0, at: now.addingTimeInterval(2), includePrior: true))
            XCTAssertTrue(historyView.headerReadingText == "88.0" && controller.escape() && controller.drilldown == nil)
        }

        let snap = U.otlpTokenSnapshot(value: 42, at: now)
        var currentTime: TimeInterval = 1_000, fetches: [HistoryWindow] = []
        let controller = makeController(layout: layout, snapshot: snap, now: { currentTime }, historyProvider: { _, window in
            fetches.append(window)
            return ChartReading()
        })
        func step(_ delta: TimeInterval, expectCount: Int, line: UInt = #line) async {
            currentTime += delta
            controller.update(snap)
            await U.drainMainTasks()
            XCTAssertEqual(fetches.count, expectCount, line: line)
        }
        controller.clickCard(0)
        await U.drainMainTasks()
        XCTAssertEqual(fetches, [.hour])
        await step(1, expectCount: 1)
        await step(9, expectCount: 2)
        let historyView = try XCTUnwrap(controller.drilldown?.historyView)
        for (window, throttled, ready, afterSwitch, afterReady) in [(HistoryWindow.day, 15.0, 16.0, 3, 4), (.week, 60.0, 61.0, 5, 6)] {
            historyView.onWindowChange?(window)
            await U.drainMainTasks()
            XCTAssertEqual(fetches.count, afterSwitch)
            await step(throttled, expectCount: afterSwitch)
            await step(ready, expectCount: afterReady)
        }
    }

    func testShortScreenClampingShowOrderingAndLiveBatteryResize() throws {
        let initialScreen = NSRect(x: 0, y: 0, width: 1280, height: 180), resizedScreen = NSRect(x: 0, y: 0, width: 1280, height: 220), shortPopupScreen = NSRect(x: 0, y: 0, width: 1280, height: 340)
        let clampCtrl = makeController()
        clampCtrl.panels.screenFrameProvider = { _ in initialScreen }
        clampCtrl.present(layout: U.popupLayout(modules: [.memory, .disk, .network, .cpu]), snapshot: panelSnap)
        clampCtrl.clickCard(0)
        let inset = PopupPlacement.topMargin + PopupPlacement.sideMargin, scroll = try XCTUnwrap(clampCtrl.panels.secondaryView?.enclosingScrollView)
        XCTAssertTrue(clampCtrl.panels.hasSecondary && clampCtrl.panels.secondaryView?.enclosingScrollView != nil && (clampCtrl.panels.visibleFrames.first?.height ?? .infinity) <= initialScreen.height - inset)
        XCTAssertEqual(scroll.frame.height, initialScreen.height - inset, accuracy: 0.5)
        clampCtrl.panels.screenFrameProvider = { _ in resizedScreen }
        clampCtrl.panels.reposition(anchor: clampCtrl.panel.frame)
        clampCtrl.reclampForActiveScreen(visibleFrame: shortPopupScreen)
        XCTAssertTrue(clampCtrl.panels.secondaryView?.enclosingScrollView != nil)
        U.assertApprox([(scroll.frame.height, resizedScreen.height - inset), (clampCtrl.panel.contentLayoutRect.height, PopupController.clampedContentSize(try XCTUnwrap(clampCtrl.content).contentSize, visibleFrame: shortPopupScreen).height)])

        final class OriginBox: @unchecked Sendable {
            let panel: PopupPanel
            var value: NSPoint?
            init(_ panel: PopupPanel) { self.panel = panel }
        }
        let showCtrl = makeController(), captured = OriginBox(showCtrl.panel)
        let observation = showCtrl.panel.observe(\.isVisible, options: [.new]) { _, change in
            if change.newValue == true { MainActor.assumeIsolated { if captured.value == nil { captured.value = captured.panel.frame.origin } } }
        }
        defer { observation.invalidate() }
        let (_, button) = U.anchoredStatusBarButton(frame: NSRect(x: 500, y: 700, width: 80, height: 37))
        showCtrl.show(layout: singleCardPopup(.cpu), snapshot: .empty, button: button)
        XCTAssertTrue(captured.value != nil && captured.value != .zero && captured.value == showCtrl.panel.frame.origin)

        let batCtrl = makeController(), rowHeight = DS.Metrics.powerBatteryRowHeight + DS.Metrics.powerBatteryRowGap
        let battery = BatteryStatus(percent: 64, state: .charging, watts: 18, minutesRemaining: 42)
        batCtrl.show(layout: SurfaceLayout(surface: .popup, cards: [BuiltinCards.cpu(), BuiltinCards.power()]), snapshot: AppSnapshot(battery: nil, generatedAt: now), button: button)
        let content = try XCTUnwrap(batCtrl.content), powerCard = try XCTUnwrap(content.rows.last?.view), batteryLeaf = try XCTUnwrap(U.views(of: BatteryLeafView.self, in: powerCard).first)
        let initialPanelH = batCtrl.panel.contentLayoutRect.height, initialContentH = content.contentSize.height, initialTopY = batCtrl.panel.frame.maxY
        for (step, (status, extra)) in [(BatteryStatus?.none, CGFloat(0)), (battery, rowHeight), (nil, 0)].enumerated() {
            if step > 0 { batCtrl.update(AppSnapshot(battery: status, generatedAt: now.addingTimeInterval(Double(step)))) }
            U.assertApprox([(content.contentSize.height, initialContentH + extra), (batCtrl.panel.contentLayoutRect.height, initialPanelH + extra),
                            (batCtrl.panel.frame.maxY, initialTopY), (powerCard.frame.height, BuiltinCards.Height.power + extra), (batteryLeaf.frame.height, extra)])
        }
    }

    func testPointerOverAnchorUsesStatusWindowFrameAndActiveScreenIntersectsScreens() {
        let (anchorWindow, button) = U.anchoredStatusBarButton(frame: NSRect(x: 800, y: 945, width: 80, height: 37)), topEdge = NSPoint(x: 840, y: 982)
        XCTAssertTrue(PopupPlacement.screenRect(of: button) == anchorWindow.frame && !PopupController.closesOnFocusLoss(libraryVisible: false, pointerOverAnchor: PopupPlacement.isPointer(topEdge, overAnchor: button), pointerNearPopup: false))
        for (pt, expected) in [(NSPoint(x: 840, y: 981), true), (topEdge, true), (NSPoint(x: 799, y: 960), false), (NSPoint(x: 840, y: 944), false)] {
            XCTAssertEqual(PopupPlacement.isPointer(pt, overAnchor: button), expected)
        }
        let primary = (frame: NSRect(x: 0, y: 0, width: 1_440, height: 900), visibleFrame: NSRect(x: 0, y: 0, width: 1_440, height: 875))
        let secondary = (frame: NSRect(x: 1_440, y: 0, width: 1_920, height: 1_080), visibleFrame: NSRect(x: 1_440, y: 0, width: 1_920, height: 1_055))
        for (anchor, screens, fallback, expected) in [
            (NSRect(x: 2_800, y: 1_043, width: 80, height: 37) as NSRect?, [primary, secondary], primary.visibleFrame as NSRect?, secondary.visibleFrame),
            (nil, [primary, secondary], primary.visibleFrame, primary.visibleFrame), (NSRect(x: -500, y: -500, width: 40, height: 30), [primary, secondary], nil, primary.visibleFrame),
            (nil, [], nil, PopupPanels.fallbackScreenFrame), (NSRect(x: 1_438, y: 800, width: 80, height: 37), [primary, secondary], primary.visibleFrame, secondary.visibleFrame),
            (NSRect(x: 1_440, y: 800, width: 80, height: 37), [primary, secondary], primary.visibleFrame, secondary.visibleFrame),
        ] { XCTAssertEqual(PopupPlacement.screenFrame(for: anchor, screens: screens, fallback: fallback), expected) }
        XCTAssertEqual(AppController.clampedWindowFrame(NSRect(x: 1_430, y: 200, width: 400, height: 300), screens: [primary.visibleFrame, secondary.visibleFrame])?.minX, secondary.visibleFrame.minX)
    }

    func testDrilldownAndSecondaryPanelRefreshThemeAppearanceLanguageAndChartKind() throws {
        try U.withVisualDefaults(theme: .aurora, language: .english) {
            let single = makeController(mode: .singleWindow, layout: singleCardPopup(.cpu))
            single.clickCard(0)
            let drill = try XCTUnwrap(single.drilldown), back = try XCTUnwrap(U.buttons(in: drill).first), auroraAccent = DS.Color.data(.accent)
            XCTAssertEqual(back.contentTintColor, auroraAccent)
            DS.theme = .ember
            single.applyTheme()
            XCTAssertTrue(back.contentTintColor == DS.Color.data(.accent) && back.contentTintColor != auroraAccent)
            for language in [AppLanguage.simplifiedChinese, .english] {
                L10n.shared.language = language
                drill.needsLayout = true
                drill.layoutSubtreeIfNeeded()
                XCTAssertEqual([back.title, back.accessibilityLabel()], [L10n.shared.text("popup.nav.back"), L10n.shared.text("popup.nav.back")])
            }
            let panel = try XCTUnwrap(drill.panel)
            (drill.needsDisplay, panel.needsDisplay, DS.theme, drill.appearance) = (false, false, .aurora, NSAppearance(named: .darkAqua))
            drill.viewDidChangeEffectiveAppearance()
            XCTAssertTrue(back.contentTintColor == DS.Color.data(.accent) && drill.needsDisplay && panel.needsDisplay)

            let layout = U.popupLayout(modules: [.memory, .cpu, .network]), snap = U.networkSnapshot(at: now), controller = makeController(layout: layout, snapshot: snap)
            XCTAssertFalse(controller.panels.secondaryWindow.hidesOnDeactivate)
            WindowPresentation.present(controller.panel)
            @MainActor func switchLanguage(_ language: AppLanguage) {
                L10n.shared.language = language
                controller.rebuild(layout: layout, snapshot: snap)
            }
            controller.clickCard(0)
            let memoryView = try XCTUnwrap(controller.panels.secondaryView), rangeButton = try XCTUnwrap(U.views(of: HistoryRangeControl.self, in: memoryView).first)
            XCTAssertEqual([memoryView.trendTarget?.title, rangeButton.accessibilityLabel()], [L10n.shared.text("popup.memory"), L10n.shared.text("history.range.label")])
            switchLanguage(.simplifiedChinese)
            XCTAssertEqual([memoryView.trendTarget?.title, memoryView.trendViewport?.title, rangeButton.accessibilityLabel()], [L10n.shared.text("popup.memory"), L10n.shared.text("popup.memory"), L10n.shared.text("history.range.label")])
            for (cardIndex, rowID, language, key, readText) in [
                (1, "cpu.uptime", AppLanguage.english, LocalizationKey("panel.uptime.poweredOn"), { (v: ModulePanelView) in (v.inlineCard as? UptimeCardView)?.rows.first?.label }),
                (2, "network.interface.en0", .simplifiedChinese, LocalizationKey("interface.card.interface"), { (v: ModulePanelView) in (v.inlineCard as? InterfaceCardView)?.sections.first?.title }),
            ] {
                controller.clickCard(cardIndex)
                let secondary = try XCTUnwrap(controller.panels.secondaryView)
                secondary.activateDetail(row: try U.rowIndex(rowID, in: secondary))
                XCTAssertEqual(readText(secondary), L10n.shared.text(key))
                switchLanguage(language)
                XCTAssertEqual(readText(secondary), L10n.shared.text(key))
            }

            let otlpCtrl = makeController(), card = Card.singleChart(ChartBinding(chart: .bars, metrics: [U.otlpRef("ai.tokens.rate", resource: "host-a")]))
            let s1 = U.tokenSeries(resource: "host-a", value: 42, attributes: ["lane": "prompt"], at: now), s2 = U.tokenSeries(resource: "host-a", value: 18, attributes: ["lane": "decode"], at: now.addingTimeInterval(1)), hostB = U.tokenSeries(resource: "host-b", value: 99, attributes: ["lane": "prompt"], at: now.addingTimeInterval(1))
            otlpCtrl.present(layout: SurfaceLayout(surface: .popup, cards: [card]), snapshot: U.snapshot([s1], at: now))
            otlpCtrl.clickCard(0)
            let otlpDrill = try XCTUnwrap(otlpCtrl.drilldown), historyView = try XCTUnwrap(otlpDrill.historyView)
            for (step, (series, title, chart)) in [([s1], "Tokens/s", HistoryChartKind.bars), ([s1, s2, hostB], "Tokens/s · host-a", .stackedBars), ([s1], "Tokens/s", .bars)].enumerated() {
                if step > 0 { otlpCtrl.update(U.snapshot(series, at: now.addingTimeInterval(Double(step)))) }
                XCTAssertTrue([otlpDrill.title, otlpDrill.titleLabel.stringValue, historyView.title] == [title, title, title] && historyView.chart == chart)
            }
        }
    }

    func testProcessPrewarmCancellationWarmUpRetriesAndCacheLifecycle() async throws {
        let snap = panelSnap, expected = sampleProcs, gpuLayout = singleCardPopup(.gpu), cpuLayout = singleCardPopup(.cpu)
        let seedController = makeController(layout: cpuLayout, snapshot: snap, show: true, processProvider: { expected })
        await assertEventually { seedController.panels.freshProcesses()?.count == expected.count }
        seedController.hoverCard(0)
        XCTAssertEqual(seedController.panels.secondaryView?.processes?.count, expected.count)
        seedController.setPaused(true)
        XCTAssertNil(seedController.panels.freshProcesses())
        seedController.close()

        var started = 0, cancelled = 0
        let cancelCtrl = makeController(processProvider: {
            started += 1
            try? await Task.sleep(for: .seconds(5))
            if Task.isCancelled { cancelled += 1 }
            return expected
        })
        for (step, (checkTimer, trigger)) in [(true, { cancelCtrl.close() }), (false, { NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: cancelCtrl.panel) }), (false, { cancelCtrl.setPaused(true) })].enumerated() {
            let expectedCount = step + 1
            cancelCtrl.show(layout: gpuLayout, snapshot: snap, button: nil)
            await assertEventually { started == expectedCount }
            trigger()
            XCTAssertNil(cancelCtrl.processPrewarmTask)
            await assertEventually { cancelled == expectedCount }
            if checkTimer { XCTAssertFalse(cancelCtrl.panels.hasActiveProcessTimer) }
            await U.drainMainTasks()
            XCTAssertTrue(cancelCtrl.processPrewarmTask == nil && started == expectedCount)
        }
        cancelCtrl.close()
        cancelCtrl.show(layout: gpuLayout, snapshot: snap, button: nil)
        await U.drainMainTasks()
        XCTAssertTrue(cancelCtrl.processPrewarmTask == nil && started == 3)

        for mode in [PopupNavigationMode.dualColumn, .singleWindow] {
            var calls = 0
            let retryCtrl = makeController(mode: mode, layout: cpuLayout, snapshot: snap, retryDelay: 0.01, processProvider: {
                calls += 1
                return calls == 1 ? nil : expected
            })
            mode == .dualColumn ? retryCtrl.hoverCard(0) : retryCtrl.clickCard(0)
            let panel = try XCTUnwrap(mode == .dualColumn ? retryCtrl.panels.secondaryView : retryCtrl.drilldown?.panel)
            await assertEventually { panel.processes?.count == expected.count }
            XCTAssertEqual(calls, 2)
        }
        var nilCalls = 0
        let capped = makeController(mode: .singleWindow, layout: cpuLayout, snapshot: snap, retryDelay: 0.01, processProvider: {
            nilCalls += 1
            return nil
        })
        capped.clickCard(0)
        await assertEventually { nilCalls == 3 }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(nilCalls, 3, "warm-up retries must cap at 2 retries (3 total calls)")

        let gate = AsyncGate()
        var currentTime: TimeInterval = 1_000, cacheCalls = 0
        let cacheCtrl = makeController(layout: U.popupLayout(modules: [.cpu, .memory, .disk]), snapshot: snap, processProvider: {
            cacheCalls += 1
            if cacheCalls == 1 { return expected }
            await gate.wait()
            return nil
        })
        cacheCtrl.panels.now = { currentTime }
        cacheCtrl.hoverCard(0)
        await assertEventually { cacheCtrl.panels.freshProcesses()?.count == expected.count }
        currentTime += 1.0
        cacheCtrl.panels.dismissForHover(pointer: NSPoint(x: -500, y: -500))
        XCTAssertTrue(!cacheCtrl.panels.hasSecondary && cacheCtrl.panels.freshProcesses()?.count == expected.count)
        for index in [1, 2] {
            cacheCtrl.hoverCard(index)
            XCTAssertEqual(cacheCtrl.panels.secondaryView?.processes?.count, expected.count)
        }
        currentTime += PopupPanels.processCacheTTL + 0.5
        XCTAssertNil(cacheCtrl.panels.freshProcesses())
        cacheCtrl.panels.seedProcesses(expected)
        XCTAssertEqual(cacheCtrl.panels.freshProcesses()?.count, expected.count)
        cacheCtrl.close()
        XCTAssertNil(cacheCtrl.panels.freshProcesses())
        await gate.release()
    }

    func testProcessThrottlingTimerToleranceAndPauseResumeSemantics() async throws {
        let snap = panelSnap, expected = sampleProcs, dualLayout = U.popupLayout(modules: [.cpu, .memory])
        var currentTime: TimeInterval = 500, throttleCalls = 0
        let throttleCtrl = makeController(mode: .singleWindow, layout: dualLayout, snapshot: snap, now: { currentTime }, processProvider: {
            throttleCalls += 1
            return []
        })
        throttleCtrl.clickCard(0)
        await U.drainMainTasks()
        XCTAssertEqual(throttleCalls, 1)
        for (delta, count) in [(1.0, 1), (0.9, 1), (0.1, 2)] {
            currentTime += delta
            throttleCtrl.update(snap)
            await U.drainMainTasks()
            XCTAssertEqual(throttleCalls, count)
        }
        XCTAssertTrue(throttleCtrl.escape())
        currentTime += 0.1
        throttleCtrl.clickCard(1)
        await U.drainMainTasks()
        XCTAssertEqual(throttleCalls, 3)

        throttleCtrl.setNavigationMode(.dualColumn)
        throttleCtrl.present(layout: dualLayout, snapshot: snap)
        throttleCtrl.clickCard(0)
        XCTAssertEqual(try XCTUnwrap(throttleCtrl.panels.processTimer).tolerance, 0.2, accuracy: 0.001)

        var pauseTime: TimeInterval = 1_000, pauseCalls = 0
        let pauseCtrl = makeController(layout: singleCardPopup(.cpu), snapshot: snap, now: { pauseTime }, show: true, processProvider: {
            pauseCalls += 1
            return expected
        })
        pauseCtrl.clickCard(0)
        XCTAssertTrue(pauseCtrl.panels.hasSecondary && pauseCtrl.panels.hasActiveProcessTimer)
        await U.drainMainTasks()
        pauseCtrl.setPaused(true)
        let callsWhilePaused = pauseCalls
        XCTAssertFalse(pauseCtrl.panels.hasActiveProcessTimer)
        pauseCtrl.clickCard(0)
        XCTAssertFalse(pauseCtrl.panels.hasSecondary)
        pauseCtrl.clickCard(0)
        await U.drainMainTasks()
        XCTAssertTrue(pauseCtrl.panels.hasSecondary && !pauseCtrl.panels.hasActiveProcessTimer && pauseCalls == callsWhilePaused)
        pauseCtrl.setPaused(false)
        XCTAssertTrue(pauseCtrl.panels.hasActiveProcessTimer)
        await assertEventually { pauseCalls > callsWhilePaused }

        pauseCtrl.setNavigationMode(.singleWindow)
        pauseCtrl.clickCard(0)
        await U.drainMainTasks()
        pauseCtrl.setPaused(true)
        let pausedDrillCalls = pauseCalls
        pauseTime += 5
        pauseCtrl.update(snap)
        await U.drainMainTasks()
        XCTAssertEqual(pauseCalls, pausedDrillCalls)
        pauseCtrl.setPaused(false)
        await assertEventually { pauseCalls > pausedDrillCalls }

        for isVisible in [true, false] {
            var visCalls = 0
            let visCtrl = makeController(mode: .singleWindow, layout: singleCardPopup(.cpu), snapshot: snap, show: isVisible, processProvider: {
                visCalls += 1
                return expected
            })
            visCtrl.setPaused(true)
            visCtrl.clickCard(0)
            let drillPanel = try XCTUnwrap(visCtrl.drilldown?.panel), beforeUnpause = visCalls
            XCTAssertTrue(visCtrl.panel.isVisible == isVisible && drillPanel.processes == nil)
            visCtrl.setPaused(false)
            if isVisible {
                XCTAssertTrue(visCtrl.drilldown?.panel === drillPanel)
                await assertEventually { visCalls == beforeUnpause + 1 && drillPanel.processes?.count == expected.count }
            } else {
                await U.drainMainTasks()
                XCTAssertEqual(visCalls, 0)
            }
        }
    }

    func testEnclosingAppBundlePathAndProcessPresentationCacheStability() throws {
        U.withFreshProcessCache {
            let chromeApp = "/Applications/Google Chrome.app"
            let chromeHelperBundle = "\(chromeApp)/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper (Renderer).app"
            let chromeHelperExec = "\(chromeHelperBundle)/Contents/MacOS/Google Chrome Helper (Renderer)"
            for (path, expected) in [
                ("/Applications/Safari.app/Contents/MacOS/Safari", "/Applications/Safari.app"),
                ("/Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper (Renderer).app/Contents/MacOS/Antigravity Helper (Renderer)", "/Applications/Antigravity.app"),
                ("\(chromeApp)/Contents/Frameworks/Google Chrome Framework.framework/Versions/120.0/Helpers/Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)", chromeApp),
                ("/usr/bin/swift", nil), ("/Applications/Safari.app", nil), ("/Applications/Safari.app/Contents/", nil), ("/Applications/.app/Contents/MacOS/tool", nil), ("/", nil), ("", nil),
            ] as [(String, String?)] { XCTAssertEqual(ModulePanelView.enclosingAppBundlePath(forExecutablePath: path), expected, path) }

            let chromeIcon = NSImage(size: NSSize(width: 32, height: 32)), helperIcon = NSImage(size: NSSize(width: 32, height: 32)), cliIcon = NSImage(size: NSSize(width: 16, height: 16))
            let helper1 = ProcessSample(pid: 42_001, name: "Google Chrome Helper (Renderer)", cpuFraction: 0.2, memoryBytes: 100)
            let helper2 = ProcessSample(pid: 42_002, name: "Google Chrome Helper (GPU)", cpuFraction: 0.1, memoryBytes: 100)
            var counts = [0, 0, 0]
            func count<T>(_ idx: Int, _ value: T) -> T {
                counts[idx] += 1
                return value
            }
            @MainActor func resolve(_ sample: ProcessSample, path: String, app: (String?, String?, NSImage?)? = nil, expectedIconPath: String? = nil, icon: NSImage? = nil) -> (displayName: String, icon: NSImage?) {
                let p = ModulePanelView.processPresentation(for: sample, executablePath: { _ in count(0, path) }, runningApp: { _ in count(1, app) }, iconLoader: { loaded in
                    if let expectedIconPath { XCTAssertEqual(loaded, expectedIconPath) }
                    return count(2, icon)
                })
                return (p.displayName, p.icon)
            }
            let first = resolve(helper1, path: chromeHelperExec, app: ("Google Chrome Helper", chromeHelperBundle, helperIcon), expectedIconPath: chromeApp, icon: chromeIcon)
            XCTAssertTrue(first.displayName == "Google Chrome Helper" && first.icon != nil && counts == [1, 1, 1])
            for (sample, path, app, icon, name, sameIcon, expectedCounts) in [
                (helper1, chromeHelperExec, nil as (String?, String?, NSImage?)?, nil as NSImage?, first.displayName, true, [1, 1, 1]),
                (helper2, chromeHelperExec, (nil, nil, nil), nil, helper2.name, true, [2, 2, 1]),
                (ProcessSample(pid: helper1.pid, name: "swiftc", cpuFraction: 0.3, memoryBytes: 200), "/usr/bin/swiftc", nil, cliIcon, "swiftc", false, [3, 3, 2]),
            ] {
                let result = resolve(sample, path: path, app: app, icon: icon)
                XCTAssertTrue(result.displayName == name && (result.icon === first.icon) == sameIcon && counts == expectedCounts)
            }
            U.fillProcessCache(count: ModulePanelView.maxCachedIcons + 20, pidBase: 50_000, prefix: "worker", dir: "/usr/bin", icon: cliIcon)
            XCTAssertTrue(ProcessPresentationCache.entries.count <= ModulePanelView.maxCachedIcons && ProcessPresentationCache.icons.count <= ModulePanelView.maxCachedIcons)

            for language in [AppLanguage.english, .simplifiedChinese] {
                U.withLanguage(language) {
                    let base = L10n.shared.text("panel.processes"), scoped = ModulePanelView.processHeaderTitle(base: base, titleRow: .readWriteHeaders)
                    XCTAssertEqual([scoped, ModulePanelView.processHeaderTitle(base: base, titleRow: .scope("panel.processes.scope.user"))],
                                   [L10n.shared.text("panel.processes.scope.title", base, L10n.shared.text("panel.processes.scope.user")), base])
                    XCTAssertLessThanOrEqual(TextDraw.width(scoped, font: DS.Font.sectionHeader), DS.Metrics.modulePanelWidth(.disk) - 32 - ModulePanelView.ProcessColumns.readWrite.totalWidth - 6)
                }
            }
        }
    }
}

/// Hover close rule after grace: re-reads pointer when grace fires.
@MainActor
final class HoverClosePlanTests: XCTestCase {
    func testHoverExitCloseRules() {
        let popup = NSRect(x: 2_216, y: 32, width: 301, height: 588), secondary = NSRect(x: 1_915, y: 377, width: 301, height: 361)
        for (pointer, detail, expected) in [
            (NSPoint(x: 40, y: 40), secondary as NSRect?, true), (NSPoint(x: secondary.midX, y: secondary.midY), secondary, false),
            (NSPoint(x: popup.midX, y: popup.midY), secondary, false), (NSPoint(x: secondary.midX, y: secondary.midY), nil, true),
        ] { XCTAssertEqual(PopupPanels.closesOnHoverExit(pointer: pointer, popup: popup, secondary: detail), expected) }
    }
}

/// Second-level panel flush docking and asymmetric screen clamping (6pt sides/bottom, 2pt top).
final class PanelPlacementTests: XCTestCase {
    private let screen = NSRect(x: 0, y: 0, width: 1_440, height: 900)
    func testAPanelToTheRightTouchesTheParentEdge() { XCTAssertEqual(PopupPlacement.panelX(toTheRight: true, parent: NSRect(x: 700, y: 400, width: 301, height: 600), width: 272, screen: screen), 1_001) }
    func testPanelEdgeTouchingAndScreenClamping() {
        let cases: [(CGFloat, CGFloat)] = [
            (PopupPlacement.panelX(toTheRight: false, parent: NSRect(x: 900, y: 400, width: 301, height: 600), width: 391, screen: screen), 509.0),
            (PopupPlacement.panelX(toTheRight: true, parent: NSRect(x: 1_300, y: 400, width: 301, height: 600), width: 272, screen: screen), CGFloat(1_440 - 272 - 6)),
            (PopupPlacement.panelY(top: 900, height: 646, screen: screen), CGFloat(900 - 646 - 2)),
            (PopupPlacement.panelY(top: 300, height: 646, screen: screen), 6.0),
        ]
        for (actual, expected) in cases { XCTAssertEqual(actual, expected) }
    }
}

/// Popup anchoring below status item's left edge, multi-display negative coordinates, and hover grace.
final class PopupPlacementTests: XCTestCase {
    private let screen = NSRect(x: 0, y: 0, width: 3_008, height: 1_660), item = NSRect(x: 2_334, y: 1_636, width: 146, height: 24), size = NSSize(width: 301, height: 734)
    func testPopupAnchoringAndClamping() {
        let origin = PopupPlacement.origin(anchor: item, size: size, screen: screen)
        let actual: [CGFloat] = [
            origin.x, origin.y,
            PopupPlacement.origin(anchor: NSRect(x: 10, y: 1_636, width: 146, height: 24), size: size, screen: screen).x,
            PopupPlacement.origin(anchor: item, size: NSSize(width: 301, height: 1_700), screen: screen).y,
        ]
        let expected: [CGFloat] = [2_324.0, CGFloat(1_636 - 734 - 5), 6.0, CGFloat(1_660 - 1_700 - 2)]
        XCTAssertEqual(actual, expected)
    }
    func testAPopupOnADisplayLeftOfTheMainOneStaysOnThatDisplay() {
        let secondary = NSRect(x: -3_008, y: 0, width: 3_008, height: 1_660), origin = PopupPlacement.origin(anchor: NSRect(x: -700, y: 1_636, width: 116, height: 24), size: size, screen: secondary)
        XCTAssertEqual([origin.x, origin.y], [-710.0, CGFloat(1_636 - 734 - 5)])
        XCTAssertTrue(secondary.contains(NSRect(origin: origin, size: size))
                      && PopupPlacement.origin(anchor: NSRect(x: -10, y: 1_636, width: 116, height: 24), size: size, screen: secondary).x == secondary.maxX - 301 - 6)
    }
    func testTheHoverGraceCoversTheReferencesDiagonalCrossing() {
        XCTAssertEqual(PopupPanels.hoverGrace, 0.25, accuracy: 0.0001)
        XCTAssertGreaterThan(PopupPanels.hoverGrace, 0.126 * 1.5)
    }
}
