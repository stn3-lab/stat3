import AppKit
import os
import XCTest
@testable import Stat3UI
@testable import Stat3Charts
import Stat3Model
import Stat3Sources

/// The embedded trend viewport pinned above a module's second-level rows: its default metric,
/// in-place switching, click-locking, inline non-history cards and R5 withholding.
@MainActor
final class EmbeddedTrendViewportTests: XCTestCase {
    private typealias U = UITestSupport
    private let now = U.referenceDate

    func testViewportDefaultsMirroredOmissionAndMeasuredHeight() throws {
        for module in PopupModule.allCases { XCTAssertEqual(ModulePanelView.defaultTrendTarget(for: module).refs.first?.name, module.primaryMetricName, "\(module.rawValue) should open on its overview metric") }
        let bare = U.modulePanel(.cpu), embedded = U.modulePanel(.cpu, showsTrendViewport: true), viewport = embedded.trendViewport
        XCTAssertTrue(embedded.preferredSize.height == bare.preferredSize.height + DS.Metrics.moduleTrendViewportHeight + DS.Metrics.moduleTrendViewportGap
                      && viewport?.frame.minY == 0 && viewport?.frame.height == DS.Metrics.moduleTrendViewportHeight
                      && viewport?.honorsFreshness == true && embedded.trendTarget?.refs.first?.name == BuiltinMetrics.cpuUtilization.name)
        for (module, snap) in [(PopupModule.disk, U.diskSnapshot()), (.network, U.networkSnapshot(at: now))] {
            let vp = try XCTUnwrap(U.modulePanel(module, snapshot: snap, showsTrendViewport: true).trendViewport)
            XCTAssertTrue(vp.showsHeaderReading && vp.headerReadingText == nil && vp.legendReadouts.count == 2 && vp.legendReadouts.allSatisfy { $0.value != MetricFormatter.missing }, module.rawValue)
        }
    }

    func testTheViewportHeaderCarriesTheLivePrimaryReading() {
        let fresh = U.modulePanel(.cpu, snapshot: U.cpuSnapshot(), showsTrendViewport: true)
        XCTAssertTrue(fresh.trendViewport?.showsHeaderReading == true && fresh.trendViewport?.headerText == L10n.shared.text("popup.cpu") && fresh.trendViewport?.headerReadingText == "30%")
        let staleSeries = U.cpuCoreSeries(count: 4, efficiencyCount: 2, at: now) { Double(10 + $0 * 10) / 100 } + [U.series(BuiltinMetrics.cpuUtilization, 0.3, at: now, freshness: U.stale(at: now))]
        for snap in [AppSnapshot.empty, U.snapshot(staleSeries, at: now)] {
            XCTAssertEqual(U.modulePanel(.cpu, snapshot: snap, showsTrendViewport: true).trendViewport?.headerReadingText, MetricFormatter.missing)
        }
    }

    func testApplyTrendSeedsAndPreservesLiveReadingAcrossPendingAndEmptyFetches() async throws {
        let view = hostedCPUPanel(), window = view.window
        defer { withExtendedLifetime(window) {} }
        let viewport = try XCTUnwrap(view.trendViewport), gate = TrendFetchGate()
        configureGatedTrend(on: view, gate: gate)
        let firstTask = try XCTUnwrap(view.trendFetcher.task)
        await gate.waitUntilStarted(1)
        XCTAssertTrue(viewport.reading.series.first?.key.metric.name == BuiltinMetrics.cpuUtilization.name && viewport.headerReadingText == "30%")

        try hoverCore0(in: view)
        let secondTask = try XCTUnwrap(view.trendFetcher.task)
        await gate.waitUntilStarted(2)
        XCTAssertTrue(viewport.reading.series.first?.key.metric.name == BuiltinMetrics.cpuCoreUtilization.name && viewport.reading.series.first?.key.attributes["cpu"] == "0" && viewport.headerReadingText == "10%")

        let fetched = ChartReading(series: [U.series(BuiltinMetrics.cpuCoreUtilization, 0.75, attributes: ["cpu": "0", "cluster": "E"], at: now)])
        await gate.resume(1, with: ChartReading())
        await firstTask.value
        await gate.resume(2, with: fetched)
        await secondTask.value
        XCTAssertTrue(viewport.reading == fetched && viewport.headerReadingText == "75%")

        let emptyView = hostedCPUPanel(), emptyWindow = emptyView.window, emptyViewport = try XCTUnwrap(emptyView.trendViewport)
        defer { withExtendedLifetime(emptyWindow) {} }
        var fetches = 0
        emptyView.configureTrend(provider: { _, _ in
            fetches += 1
            return ChartReading()
        }, availability: nil, window: .hour)
        await emptyView.trendFetcher.task?.value
        XCTAssertTrue(fetches == 1 && emptyViewport.reading.series.first?.key.metric.name == BuiltinMetrics.cpuUtilization.name && emptyViewport.headerReadingText == "30%")
        emptyView.update(U.snapshot([U.series(BuiltinMetrics.cpuUtilization, 0.65, at: now.addingTimeInterval(2))], at: now.addingTimeInterval(2)))
        await emptyView.trendFetcher.task?.value
        XCTAssertTrue(fetches == 1 && emptyViewport.headerReadingText == "65%", "throttled .hour update must keep header reading live without re-querying SQLite")
    }

    func testPeriodicUpdateThrottlesHourDayAndWeekTrendFetchesWhileTargetOrWindowChangesFetchImmediately() async throws {
        var clock: TimeInterval = 100, requests: [([MetricRef], HistoryWindow)] = []
        let view = hostedCPUPanel(), window = view.window, viewport = try XCTUnwrap(view.trendViewport)
        defer { withExtendedLifetime(window) {} }
        view.now = { clock }
        view.configureTrend(provider: { refs, w in
            requests.append((refs, w))
            return ChartReading()
        }, availability: nil, window: .day)
        await view.trendFetcher.task?.value
        XCTAssertTrue(requests.count == 1 && requests.last?.1 == .day)

        for (time, expectedCount, expectedWindow, expectedMetric, action) in [
            (101.0, 1, nil as HistoryWindow?, nil as MetricName?, { view.update(view.snapshot) } as () throws -> Void),
            (129, 1, nil, nil, { view.update(view.snapshot) }), (130, 2, nil, nil, { view.update(view.snapshot) }),
            (131, 3, .week, nil, { viewport.onWindowChange?(.week) }), (250, 3, nil, nil, { view.update(view.snapshot) }),
            (251, 4, nil, nil, { view.update(view.snapshot) }), (252, 5, nil, BuiltinMetrics.cpuCoreUtilization.name, { try self.hoverCore0(in: view) }),
            (253, 6, .hour, nil, { viewport.onWindowChange?(.hour) }),
            (254, 6, nil, nil, { view.update(view.snapshot) }),
            (262, 6, nil, nil, { view.update(view.snapshot) }),
            (263, 7, .hour, nil, { view.update(view.snapshot) }),
            (264, 8, .minute, nil, { viewport.onWindowChange?(.minute) }),
            (265, 9, .minute, nil, { view.update(view.snapshot) }),
        ] {
            clock = time
            try action()
            await view.trendFetcher.task?.value
            XCTAssertTrue(requests.count == expectedCount && (expectedWindow == nil || requests.last?.1 == expectedWindow) && (expectedMetric == nil || requests.last?.0.first?.name == expectedMetric), "at t=\(time)")
        }
    }

    func testDiskActivityBootTotalsExpansionAndStaleWithholding() throws {
        let stale = U.stale(reason: .sourceStopped, at: now), (view, viewport, totals, snap) = try diskTotalsPanel(), host = view.window
        defer { withExtendedLifetime(host) {} }
        let initialPreferred = view.preferredSize.height, initialViewportHeight = viewport.frame.height
        XCTAssertTrue(initialViewportHeight == DS.Metrics.moduleTrendViewportHeight && !viewport.showsDiskTotals && viewport.accessibilityValue() == nil)

        var sizeChanges = 0
        view.onSizeChange = { sizeChanges += 1 }
        let activity = try U.rowIndex("disk.activity", in: view)
        view.activateDetail(row: activity)
        XCTAssertTrue(sizeChanges == 1 && viewport.showsDiskTotals && viewport.chartBounds.height > 50 && viewport.byteTotals == totals)
        U.assertApprox([(viewport.frame.height, initialViewportHeight + DS.Metrics.historyTotalsHeight), (view.preferredSize.height, initialPreferred + DS.Metrics.historyTotalsHeight)], accuracy: 0.01)
        let axValue = try XCTUnwrap(viewport.accessibilityValue() as? String)
        XCTAssertTrue(axValue.contains("898.45 GB") && axValue.contains("1.53 TB"), axValue)

        let totalsTop = viewport.bounds.height - DS.Metrics.historyTotalsHeight - DS.Metrics.historyTotalsBottomMargin
        XCTAssertLessThanOrEqual(viewport.plotBounds.maxY + DS.Metrics.historyLegendGap + DS.Metrics.historyLegendHeight, totalsTop)
        let grid = try XCTUnwrap(U.rasterizeRGBA(viewport, opaqueBackground: .white))
        XCTAssertGreaterThan(grid.count(in: NSRect(x: 0, y: totalsTop + 4, width: viewport.bounds.width, height: 18)) { $0.r < 220 || $0.g < 220 || $0.b < 220 }, 20, "boot totals row must draw visible text")

        var missingTotalsSnap = snap
        missingTotalsSnap.diskByteTotals = nil
        view.update(missingTotalsSnap)
        XCTAssertTrue(viewport.byteTotals == nil && viewport.accessibilityValue() == nil)

        view.activateDetail(row: activity)
        XCTAssertTrue(sizeChanges == 2 && !viewport.showsDiskTotals && viewport.accessibilityValue() == nil)
        U.assertApprox([(viewport.frame.height, initialViewportHeight), (view.preferredSize.height, initialPreferred)], accuracy: 0.01)

        view.update(snap)
        view.activateDetail(row: activity)
        XCTAssertEqual(viewport.byteTotals, totals)
        view.update(AppSnapshot(series: [U.diskIO("read", 10_000, at: now, freshness: stale), U.diskIO("write", 20_000, at: now, freshness: stale)], hostResource: "local", diskByteTotals: totals, generatedAt: now))
        XCTAssertNil(viewport.byteTotals, "stale diskIO series must withhold frozen boot totals")
        view.update(AppSnapshot(diskByteTotals: totals, generatedAt: now))
        XCTAssertEqual(viewport.byteTotals, totals, "synthetic snapshot without diskIO series keeps boot totals")

        let details = NetworkDetails(interfaces: [U.iface("en0", ip: "192.168.1.5", wifi: true), U.iface("en1", service: "Ethernet", up: false)], location: "Automatic")
        let staleNet = U.modulePanel(.network, snapshot: AppSnapshot(series: [U.networkIO("receive", 50_000, at: now, freshness: stale), U.series(BuiltinMetrics.networkInterfaceIO, 50_000, attributes: ["direction": "receive", "interface": "en0"], at: now, freshness: stale)], hostResource: "local", network: details, generatedAt: now))
        XCTAssertTrue(staleNet.visibleInterfaces().isEmpty && staleNet.inactiveNames.isEmpty && staleNet.networkAddresses.isEmpty)
        let syntheticNet = U.modulePanel(.network, snapshot: AppSnapshot(network: details, generatedAt: now))
        XCTAssertEqual([syntheticNet.visibleInterfaces().map(\.name), syntheticNet.inactiveNames], [["en0"], ["Ethernet"]])
    }

    func testConfigureTrendRefreshesRangeAvailabilityAndPropertyChangesInvalidateDisplay() throws {
        let view = hostedCPUPanel(), host = view.window, viewport = try XCTUnwrap(view.trendViewport), picker = try XCTUnwrap(U.views(of: HistoryRangeControl.self, in: viewport).first)
        defer { withExtendedLifetime(host) {} }
        XCTAssertTrue(!picker.rangeMenu.autoenablesItems && HistoryWindow.allCases.allSatisfy { viewport.rangeItem($0)?.isEnabled == true })

        var allowed: Set<HistoryWindow> = [.minute, .fiveMinutes, .hour]
        view.configureTrend(provider: nil, availability: { allowed.contains($0) })
        for window in HistoryWindow.allCases {
            let item = try XCTUnwrap(viewport.rangeItem(window)), expected = allowed.contains(window)
            XCTAssertTrue(item.isEnabled == expected && item.title.contains(L10n.shared.text("history.window.unavailable")) == !expected, window.rawValue)
        }
        allowed = [.hour]
        picker.rebuildMenu()
        XCTAssertEqual([viewport.rangeItem(.minute)?.isEnabled, viewport.rangeItem(.hour)?.isEnabled], [false, true])

        for (label, mutate) in [("scaleMaximum", { (v: HistoryPanelView) in v.scaleMaximum = 100 }), ("scaleHeaderText", { $0.scaleHeaderText = "100°" }), ("showsHeaderReading", { $0.showsHeaderReading = false }), ("chart", { $0.chart = .stackedBars })] {
            viewport.needsDisplay = false
            mutate(viewport)
            XCTAssertTrue(viewport.needsDisplay, "changing \(label) must invalidate display")
        }

        // Changing historyWindow must mark layout & display dirty and resize rangeButton without clipping.
        U.withLanguage(.english) {
            viewport.historyWindow = .fiveMinutes
            viewport.layoutSubtreeIfNeeded()
            let narrowWidth = picker.frame.width
            (viewport.needsLayout, viewport.needsDisplay) = (false, false)
            viewport.historyWindow = .day
            XCTAssertTrue(viewport.needsLayout && viewport.needsDisplay)
            viewport.layoutSubtreeIfNeeded()
            XCTAssertEqual(picker.frame.width, picker.fittedWidth, accuracy: 0.5)
            XCTAssertGreaterThan(picker.frame.width, narrowWidth, "wider window selector must expand rangeButton without clipping")

            // Locale change via refreshRangeAvailability() must also re-layout rangeButton cleanly.
            viewport.needsLayout = false
            L10n.shared.language = .simplifiedChinese
            viewport.refreshRangeAvailability()
            XCTAssertTrue(viewport.needsLayout)
            viewport.layoutSubtreeIfNeeded()
            XCTAssertEqual(picker.frame.width, picker.fittedWidth, accuracy: 0.5)
        }
    }

    func testClickingARowLocksTheViewportAndASecondClickUnlocksIt() throws {
        let view = diskView(), activity = try U.rowIndex("disk.activity", in: view), target = try XCTUnwrap(view.detailTarget(row: activity, line: nil))
        view.activateDetail(row: activity)
        XCTAssertTrue(view.hasLockedTrend && view.lockedRow == activity && view.trendTarget?.refs == target.refs)
        move(view, toRow: try U.rowIndex("disk.processes", in: view))
        XCTAssertEqual(view.trendTarget?.refs, target.refs)
        view.activateDetail(row: activity)
        XCTAssertTrue(!view.hasLockedTrend && view.lockedRow == nil && view.trendTarget?.refs.first?.name == PopupModule.disk.primaryMetricName)
    }

    func testHoverAndClickLockingAcrossDiskCPUCoresFansAndFrequencyLines() throws {
        let disk = diskView(), activity = try U.rowIndex("disk.activity", in: disk), target = try XCTUnwrap(disk.detailTarget(row: activity, line: nil))
        move(disk, toRow: activity)
        XCTAssertTrue(disk.trendTarget?.refs == target.refs && disk.trendTarget?.chart == target.chart && !disk.hasLockedTrend)
        move(disk, toRow: try U.rowIndex("disk.processes", in: disk))
        XCTAssertEqual(disk.trendTarget?.refs.first?.name, PopupModule.disk.primaryMetricName)

        let cpuView = hostedCPUPanel()
        try hoverCore0(in: cpuView)
        XCTAssertTrue(cpuView.trendTarget?.refs.first?.name == BuiltinMetrics.cpuCoreUtilization.name && cpuView.trendTarget?.refs.first?.attributes?["cpu"] == "0" && !cpuView.hasLockedTrend)

        func assertClickLock(in view: ModulePanelView, at pt: NSPoint, row: Int, metric: MetricName, attr: (String, String), hoverAwayRow: Int? = nil, unlockedMetric: MetricName? = nil, label: String) {
            U.click(view, at: pt, up: false)
            XCTAssertTrue(view.hasLockedTrend && view.lockedRow == row && view.trendTarget?.refs.first?.name == metric && view.trendTarget?.refs.first?.attributes?[attr.0] == attr.1, label)
            if let hoverAwayRow {
                move(view, toRow: hoverAwayRow)
                XCTAssertEqual(view.trendTarget?.refs.first?.attributes?[attr.0], attr.1, "hovering away must keep lock")
            }
            U.click(view, at: pt, up: false)
            XCTAssertTrue(!view.hasLockedTrend && view.lockedRow == nil && (unlockedMetric == nil || view.trendTarget?.refs.first?.name == unlockedMetric), label)
        }

        let coreRect = try XCTUnwrap(cpuView.coreBarHitRect(index: 0))
        assertClickLock(in: cpuView, at: NSPoint(x: coreRect.midX, y: coreRect.midY), row: try U.rowIndex("cpu.cores", in: cpuView), metric: BuiltinMetrics.cpuCoreUtilization.name, attr: ("cpu", "0"), hoverAwayRow: try U.rowIndex("cpu.uptime", in: cpuView), unlockedMetric: PopupModule.cpu.primaryMetricName, label: "cpu.cores")

        let sensorsView = U.modulePanel(.sensors, snapshot: U.snapshot([
            U.series(BuiltinMetrics.fanSpeed, 1_200, attributes: ["fan": "0"], at: now), U.series(BuiltinMetrics.fanSpeed, 1_800, attributes: ["fan": "1"], at: now),
            U.series(BuiltinMetrics.cpuFrequency, 2_400_000_000, attributes: ["cluster": "E"], at: now), U.series(BuiltinMetrics.cpuFrequency, 3_600_000_000, attributes: ["cluster": "P"], at: now),
        ], at: now), fanCount: 2, showsTrendViewport: true, hosted: true)
        for (rowID, metric, attr) in [("sensors.fans", BuiltinMetrics.fanSpeed.name, ("fan", "0")), ("sensors.frequency", BuiltinMetrics.cpuFrequency.name, ("cluster", "E"))] {
            let rowIdx = try U.rowIndex(rowID, in: sensorsView), rect = sensorsView.lineRect(row: rowIdx, line: 0)
            assertClickLock(in: sensorsView, at: NSPoint(x: rect.midX, y: rect.midY), row: rowIdx, metric: metric, attr: attr, label: rowID)
        }
    }

    func testUnitChangeRefreshesTrendViewportScaleHeaderAndByteTotals() throws {
        let savedUnits = MetricFormatter.currentUnits
        defer { MetricFormatter.currentUnits = savedUnits }
        MetricFormatter.currentUnits = DisplayUnits(temperature: .celsius, space: .auto)

        let sensorsView = U.modulePanel(.sensors, snapshot: U.panelSnapshot(at: now), showsTrendViewport: true, hosted: true)
        sensorsView.activateDetail(row: try U.rowIndex("sensors.temperature", in: sensorsView))
        let tempViewport = try XCTUnwrap(sensorsView.trendViewport)
        XCTAssertEqual(tempViewport.scaleHeaderText, MetricFormatter(units: DisplayUnits(temperature: .celsius)).string(value: 100, format: .temperature))

        for (unit, expected, checkDirty) in [(TemperatureUnit.fahrenheit, "212°", true), (.celsius, "100°", false)] {
            MetricFormatter.currentUnits = DisplayUnits(temperature: unit, space: .auto)
            tempViewport.needsDisplay = false
            sensorsView.update(sensorsView.snapshot)
            XCTAssertTrue(tempViewport.scaleHeaderText == MetricFormatter(units: DisplayUnits(temperature: unit)).string(value: 100, format: .temperature) && tempViewport.scaleHeaderText == expected && (!checkDirty || tempViewport.needsDisplay))
        }

        let (disk, diskViewport, totals, diskSnap) = try diskTotalsPanel(totals: DiskByteTotals(read: 2_000_000_000, write: 1_000_000_000), wave: false)
        disk.activateDetail(row: try U.rowIndex("disk.activity", in: disk))
        diskViewport.needsDisplay = false
        MetricFormatter.currentUnits = DisplayUnits(temperature: .celsius, space: .megabytes)
        disk.update(diskSnap)
        XCTAssertTrue(diskViewport.needsDisplay && diskViewport.byteTotals == totals)
    }

    func testUnitPreferenceChangesInvalidateChartViewsHistoryAndVisiblePopup() throws {
        let savedUnits = MetricFormatter.currentUnits
        defer { MetricFormatter.currentUnits = savedUnits }
        MetricFormatter.currentUnits = DisplayUnits(temperature: .celsius, space: .gigabytes, bandwidth: .kilobytes)

        let tempReading = ChartReading(series: [U.series(BuiltinMetrics.cpuTemperature, 50, at: now)])
        let plot = PlotChartView(kind: .value, frame: NSRect(x: 0, y: 0, width: 120, height: 48))
        let ring = RingChartView(frame: NSRect(x: 0, y: 50, width: 72, height: 72))
        let history = HistoryPanelView(title: "Temp", reading: tempReading, window: .hour, scaleMaximum: nil, showsDiskTotals: true)
        history.frame = NSRect(x: 0, y: 130, width: 272, height: 156)
        let totals = DiskByteTotals(read: 2_000_000_000, write: 1_000_000_000)
        (plot.reading, ring.reading, history.byteTotals) = (tempReading, tempReading, totals)
        XCTAssertEqual(ring.valueText, "50°")
        let initialCounts = (plot.readingUpdateCount, ring.readingUpdateCount, history.contentRefreshCount, history.totalsRefreshCount)

        // Unchanged reading & units skip redundant repaints.
        (plot.reading, ring.reading, history.reading, history.byteTotals) = (tempReading, tempReading, tempReading, totals)
        XCTAssertEqual([plot.readingUpdateCount, ring.readingUpdateCount, history.contentRefreshCount, history.totalsRefreshCount],
                       [initialCounts.0, initialCounts.1, initialCounts.2, initialCounts.3])

        // Unit preference change invalidates PlotChartView, RingChartView, and HistoryPanelView even when reading/totals are equal.
        MetricFormatter.currentUnits = DisplayUnits(temperature: .fahrenheit, space: .megabytes, bandwidth: .megabits)
        (plot.reading, ring.reading, history.reading) = (tempReading, tempReading, tempReading)
        XCTAssertEqual([plot.readingUpdateCount, ring.readingUpdateCount, history.contentRefreshCount],
                       [initialCounts.0 + 1, initialCounts.1 + 1, initialCounts.2 + 1])
        XCTAssertEqual(ring.valueText, "122°")
        XCTAssertTrue((history.accessibilityLabel() ?? "").contains("122°"))

        history.byteTotals = totals
        XCTAssertEqual(history.totalsRefreshCount, initialCounts.3 + 1)

        // SurfacePresenter.applySettings(unitsChanged: true) refreshes a visible popup with unchanged snapshot.
        let (session, presenter) = try U.presenter(prefix: "stat3-units-presenter", in: self)
        let layout = SurfaceLayout(surface: .popup, cards: [.singleChart(U.binding(BuiltinMetrics.cpuTemperature, chart: .value))])
        let snap = U.snapshot([U.series(BuiltinMetrics.cpuTemperature, 50, at: now)], at: now)
        presenter.popup.show(layout: layout, snapshot: snap, button: nil)
        defer { presenter.popup.close() }
        let popupPlot = try XCTUnwrap(U.views(of: PlotChartView.self, in: try XCTUnwrap(presenter.popup.panel.contentView)).first)
        let beforePopupUpdates = popupPlot.readingUpdateCount
        MetricFormatter.currentUnits = DisplayUnits(temperature: .celsius, space: .gigabytes, bandwidth: .kilobytes)
        presenter.applySettings(snap, unitsChanged: true)
        XCTAssertEqual(popupPlot.readingUpdateCount, beforePopupUpdates + 1, "unitsChanged must refresh visible popup charts")
        XCTAssertTrue(popupPlot.needsDisplay, "unitsChanged must mark visible popup views dirty")
        _ = session
    }

    func testMergingLiveTailHandlesBackwardClockExpiryAndNewSeries() {
        let base = now
        let cpuOld = U.series(BuiltinMetrics.cpuUtilization, points: [
            ChartPoint(timestamp: base.addingTimeInterval(-10), value: 0.2),
            ChartPoint(timestamp: base, value: 0.4),
        ], at: base)

        // 1. Backward clock jump resets points to fresh.points instead of keeping future timestamps.
        let cpuBack = U.series(BuiltinMetrics.cpuUtilization, points: [
            ChartPoint(timestamp: base.addingTimeInterval(-500), value: 0.1),
            ChartPoint(timestamp: base.addingTimeInterval(-498), value: 0.3),
        ], at: base.addingTimeInterval(-498))
        let afterBack = HistoryFetchScheduler.mergingLiveTail(ChartReading(series: [cpuBack]), into: ChartReading(series: [cpuOld]), window: .hour)
        XCTAssertEqual(afterBack.primary?.points, cpuBack.points)

        // 2. All points expired clears points instead of retaining stale pre-cutoff points.
        let cpuExpiredBase = U.series(BuiltinMetrics.cpuUtilization, points: [
            ChartPoint(timestamp: base.addingTimeInterval(-7_200), value: 0.2),
        ], at: base.addingTimeInterval(-7_200))
        let cpuLiveEmpty = ChartSeries(key: cpuExpiredBase.key, display: cpuExpiredBase.display, points: [],
                                       latest: ChartPoint(timestamp: base, value: 0.6), freshness: .fresh(receivedAt: base), expectedInterval: 2)
        let afterExpiry = HistoryFetchScheduler.mergingLiveTail(ChartReading(series: [cpuLiveEmpty]), into: ChartReading(series: [cpuExpiredBase]), window: .hour)
        XCTAssertTrue(afterExpiry.primary?.points.isEmpty == true, "all-expired series must drop pre-cutoff points")

        // 3. Newly arriving series in live is appended alongside existing series.
        let gpuNew = U.series(BuiltinMetrics.gpuUtilization, 0.75, at: base.addingTimeInterval(2))
        let cpuNext = U.series(BuiltinMetrics.cpuUtilization, 0.5, at: base.addingTimeInterval(2))
        let afterAdd = HistoryFetchScheduler.mergingLiveTail(ChartReading(series: [cpuNext, gpuNew]), into: ChartReading(series: [cpuOld]), window: .hour)
        XCTAssertEqual(afterAdd.series.map(\.key), [cpuOld.key, gpuNew.key])
        XCTAssertEqual(afterAdd.series[0].points.map(\.value), [0.2, 0.4, 0.5])
        XCTAssertEqual(afterAdd.series[1].latest?.value, 0.75)
    }

    func testKeyboardAndAccessibilityActivationOpensNetworkSettingsForDisabledPublicIP() throws {
        let snap = U.networkSnapshot(at: now)
        var axOpened = 0, keyboardOpened = 0
        let netView = U.modulePanel(.network, snapshot: snap, hosted: true), host = netView.window
        defer { withExtendedLifetime(host) {} }
        netView.onOpenNetworkSettings = { axOpened += 1 }
        let axRows = try XCTUnwrap(netView.accessibilityChildren() as? [PanelRowAccessibilityElement])
        XCTAssertTrue(axRows[try U.rowIndex("network.publicIP", in: netView)].accessibilityPerformPress() && axOpened == 1)

        let controller = U.popupController(mode: .dualColumn, layout: U.popupLayout(modules: [.network]), snapshot: snap)
        defer { controller.close() }
        controller.onAction = { if case .openNetworkSettings = $0 { keyboardOpened += 1 } }
        controller.clickCard(0)
        let secondary = try XCTUnwrap(controller.panels.secondaryView)
        controller.panels.focusFirstRow()
        for _ in 0..<(try U.rowIndex("network.publicIP", in: secondary)) { controller.panels.moveKeyboardRow(by: 1) }
        controller.panels.activateKeyboardRow()
        XCTAssertEqual(keyboardOpened, 1)
    }

    func testInlineNonHistoryCardsToggleRefreshTrendAndResizeLive() async throws {
        let disk = diskView(), diskHost = disk.window
        defer { withExtendedLifetime(diskHost) {} }
        let volume = try XCTUnwrap(disk.rows.firstIndex { $0.id.hasPrefix("disk.volume.") }), fresh = diskReadReading(512_000), gate = TrendFetchGate()
        configureGatedTrend(on: disk, gate: gate)
        let initialTask = try XCTUnwrap(disk.trendFetcher.task)
        await gate.waitUntilStarted(1)
        disk.activateDetail(row: volume)
        XCTAssertTrue(disk.subviews.contains { $0 is VolumeCardView } && disk.trendViewport?.isHidden == true && disk.hasLockedTrend && disk.lockedRow == volume && disk.trendFetcher.task == nil)
        await gate.resume(1, with: ChartReading())
        await initialTask.value
        disk.activateDetail(row: volume)
        XCTAssertTrue(!disk.subviews.contains { $0 is VolumeCardView } && disk.trendViewport?.isHidden == false && !disk.hasLockedTrend && disk.lockedRow == nil)
        let retryTask = try XCTUnwrap(disk.trendFetcher.task)
        await gate.waitUntilStarted(2)
        await gate.resume(2, with: fresh)
        await retryTask.value
        let fetchCount = await gate.beginCount
        XCTAssertTrue(fetchCount == 2 && disk.trendViewport?.reading == fresh)

        func netSnap(wifi: NetworkWiFi?, at date: Date) -> AppSnapshot { AppSnapshot(network: NetworkDetails(interfaces: [U.iface("en0", ip: "192.168.1.20", mac: "8C:85:90:11:22:33", wifiInfo: wifi)], location: nil), generatedAt: date) }
        let view = U.modulePanel(.network, snapshot: netSnap(wifi: nil, at: now), showsTrendViewport: true, hosted: true)
        view.activateDetail(row: try U.rowIndex("network.interface.en0", in: view))
        let card = try XCTUnwrap(view.inlineCard as? InterfaceCardView), initialInline = view.inlineHeight, initialPreferred = view.preferredSize.height
        XCTAssertEqual(initialInline, card.measuredHeight)
        var sizeChanges = 0
        view.onSizeChange = { sizeChanges += 1 }
        view.update(netSnap(wifi: NetworkWiFi(phyMode: "802.11ax", band: "5 GHz", transmitRateMbps: 866, rssi: -52, noise: -90, channel: "36"), at: now.addingTimeInterval(2)))
        let expectedHeight = card.measuredHeight
        XCTAssertTrue(expectedHeight > initialInline && [view.inlineHeight, card.frame.height] == [expectedHeight, expectedHeight] && sizeChanges == 1)
        XCTAssertEqual(view.preferredSize.height, initialPreferred + (expectedHeight - initialInline), accuracy: 0.01)
    }

    func testStaleAndUnavailableReadingsAreWithheldForSingleAndPairedViewports() {
        let stale = U.stale(-3_600, reason: .sourceStopped, at: now), fresh = U.series(BuiltinMetrics.cpuUtilization, 0.4, at: now)
        let staleCPU = U.series(BuiltinMetrics.cpuUtilization, 0.4, at: now, freshness: stale), unavailable = U.series(BuiltinMetrics.cpuUtilization, 0.4, at: now, freshness: .unavailable(reason: .noData))
        for (reading, honors, expected, message) in [
            (ChartReading(series: [fresh]), true, false, "fresh"), (ChartReading(series: [staleCPU]), true, true, "stale"),
            (ChartReading(series: [unavailable]), true, true, "unavailable"), (ChartReading(), true, false, "empty"), (ChartReading(series: [staleCPU]), false, false, "unflagged"),
        ] { XCTAssertEqual(HistoryPanelView.withholds(reading, honorsFreshness: honors), expected, message) }

        let liveRead = U.diskIO("read", 1_000, at: now), staleWrite = U.diskIO("write", 2_000, at: now, freshness: stale)
        let staleRead = U.diskIO("read", 1_000, at: now, freshness: stale), liveWrite = U.diskIO("write", 2_000, at: now)
        for (series, honors, drawableKeys, upKey, downKey, emptyPair) in [
            ([liveRead, staleWrite], true, [liveRead.key], liveRead.key as SeriesKey?, nil as SeriesKey?, false), ([staleRead, liveWrite], true, [liveWrite.key], nil, liveWrite.key, false),
            ([staleRead, staleWrite], true, [], nil, nil, true), ([liveRead, staleWrite], false, [liveRead.key, staleWrite.key], liveRead.key, staleWrite.key, false),
        ] {
            let reading = ChartReading(series: series), slots = HistoryPanelView.pairedSeries(reading, honorsFreshness: honors)
            XCTAssertTrue(HistoryPanelView.drawable(reading, honorsFreshness: honors).map(\.key) == drawableKeys && [slots.up?.key, slots.down?.key] == [upKey, downKey] && slots.isEmpty == emptyPair)
        }
        XCTAssertTrue(HistoryPanelView.drawable(ChartReading(series: [staleWrite]), honorsFreshness: true).isEmpty && HistoryPanelView.withholds(ChartReading(series: [staleWrite]), honorsFreshness: true))
    }

    func testTrendFetchCancellationOnSupersedeHideAndDeinit() async throws {
        let view = diskView(), host = view.window
        defer { withExtendedLifetime(host) {} }
        let (gate, cancelled, firstTask) = try await startGatedTrend(on: view)
        XCTAssertFalse(cancelled.withLock { $0.contains(1) })
        move(view, toRow: try U.rowIndex("disk.activity", in: view))
        let secondTask = try XCTUnwrap(view.trendFetcher.task)
        await gate.waitUntilStarted(2)
        XCTAssertTrue(cancelled.withLock { $0.contains(1) && !$0.contains(2) })
        let fresh = diskReadReading(420_000)
        await gate.resume(2, with: fresh)
        await secondTask.value
        XCTAssertTrue(view.trendViewport?.reading == fresh && view.trendFetcher.task == nil)
        await gate.resume(1, with: diskReadReading(999_000))
        await firstTask.value
        XCTAssertEqual(view.trendViewport?.reading, fresh, "late result from cancelled fetch must not overwrite viewport")

        let hideView = diskView(), hideHost = hideView.window
        defer { withExtendedLifetime(hideHost) {} }
        let (hideGate, hideCancelled, hideTask) = try await startGatedTrend(on: hideView)
        hideView.isHidden = true
        XCTAssertTrue(hideCancelled.withLock { $0.contains(1) } && hideView.trendFetcher.task == nil)
        await hideGate.resume(1, with: ChartReading())
        await hideTask.value

        var transient: ModulePanelView? = U.modulePanel(.cpu, snapshot: U.cpuSnapshot(), showsTrendViewport: true)
        let (deinitGate, deinitCancelled, deinitTask) = try await startGatedTrend(on: try XCTUnwrap(transient))
        transient = nil
        XCTAssertTrue(deinitCancelled.withLock { $0.contains(1) }, "deinit cancels active trend fetch")
        await deinitGate.resume(1, with: ChartReading())
        await deinitTask.value
    }

    // MARK: - Helpers
    private func hostedCPUPanel() -> ModulePanelView { U.modulePanel(.cpu, snapshot: U.cpuSnapshot(), showsTrendViewport: true, hosted: true) }
    private func diskView() -> ModulePanelView { U.modulePanel(.disk, snapshot: U.diskSnapshot(includeSecondaryVolume: false), showsTrendViewport: true, hosted: true) }
    private func diskTotalsPanel(totals: DiskByteTotals = DiskByteTotals(read: 898_450_000_000, write: 1_534_000_000_000), wave: Bool = true) throws -> (view: ModulePanelView, viewport: HistoryPanelView, totals: DiskByteTotals, snap: AppSnapshot) {
        var snap = U.diskSnapshot(includeSecondaryVolume: false, wave: wave)
        snap.diskByteTotals = totals
        let view = U.modulePanel(.disk, snapshot: snap, showsTrendViewport: true, hosted: true)
        return (view, try XCTUnwrap(view.trendViewport), totals, snap)
    }
    private func hoverCore0(in view: ModulePanelView) throws {
        let rect = try XCTUnwrap(view.coreBarHitRect(index: 0))
        U.sendMouse(.mouseMoved, to: view, flippedPoint: NSPoint(x: rect.midX, y: rect.midY))
    }
    private func diskReadReading(_ value: Double) -> ChartReading { ChartReading(series: [U.diskIO("read", value, at: now)]) }
    private func configureGatedTrend(on view: ModulePanelView, gate: TrendFetchGate, cancelled: OSAllocatedUnfairLock<Set<Int>>? = nil) {
        view.configureTrend(provider: { _, _ in
            let id = await gate.begin()
            return await withTaskCancellationHandler { await gate.suspend(id: id) } onCancel: { cancelled?.withLock { _ = $0.insert(id) } }
        }, availability: nil)
    }
    private func startGatedTrend(on view: ModulePanelView) async throws -> (TrendFetchGate, OSAllocatedUnfairLock<Set<Int>>, Task<Void, Never>) {
        let gate = TrendFetchGate(), cancelled = OSAllocatedUnfairLock(initialState: Set<Int>())
        configureGatedTrend(on: view, gate: gate, cancelled: cancelled)
        let task = try XCTUnwrap(view.trendFetcher.task)
        await gate.waitUntilStarted(1)
        return (gate, cancelled, task)
    }
    private func move(_ view: ModulePanelView, toRow index: Int) { U.sendMouse(.mouseMoved, to: view, flippedPoint: NSPoint(x: 40, y: view.rowFrame(index).midY)) }
}

private actor TrendFetchGate {
    private var nextID = 0, started: Set<Int> = [], startedWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var pending: [Int: CheckedContinuation<ChartReading, Never>] = [:], queuedResults: [Int: ChartReading] = [:]
    var beginCount: Int { nextID }
    func begin() -> Int {
        nextID += 1
        return nextID
    }
    func suspend(id: Int) async -> ChartReading {
        started.insert(id)
        startedWaiters.removeValue(forKey: id)?.resume()
        if let queued = queuedResults.removeValue(forKey: id) { return queued }
        return await withCheckedContinuation { pending[id] = $0 }
    }
    func waitUntilStarted(_ id: Int) async { if !started.contains(id) { await withCheckedContinuation { startedWaiters[id] = $0 } } }
    func resume(_ id: Int, with reading: ChartReading) {
        if let continuation = pending.removeValue(forKey: id) { continuation.resume(returning: reading) } else { queuedResults[id] = reading }
    }
}

/// History card full-width plot bounds, scale caption, time anchors, bar edges, and paired legend geometry.
@MainActor
final class HistoryAxisLabelTests: XCTestCase {
    private typealias U = UITestSupport
    private func card(chart: HistoryChartKind = .bars) -> HistoryPanelView {
        U.historyCard(title: L10n.shared.text("panel.network.bandwidth"),
                      series: [U.waveSeries(BuiltinMetrics.networkIO, 8_000, attributes: ["direction": "transmit"], count: 60, step: 10),
                               U.waveSeries(BuiltinMetrics.networkIO, 200_000, attributes: ["direction": "receive"], count: 60, step: 10)], chart: chart)
    }

    func testPlotScaleTimeAnchorsBarColumnsAndPairedLegendGeometry() {
        let mirrored = card(chart: .mirroredBars(.centered)), view = card()
        let label = HistoryPanelView.scaleLabelRect(in: view.plotBounds), anchors = HistoryPanelView.timeAnchorRects(in: view.chartBounds)
        XCTAssertEqual(anchors.count, 3)
        U.assertApprox([
            (mirrored.plotBounds.minX, DS.Metrics.historyPlotInset), (mirrored.plotBounds.maxX, mirrored.bounds.width - DS.Metrics.historyPlotInset),
            (mirrored.chartBounds.minX, mirrored.plotBounds.minX), (mirrored.chartBounds.maxX, mirrored.plotBounds.maxX),
            (label.minX, view.plotBounds.minX), (label.maxX, view.plotBounds.maxX), (label.maxY, view.chartBounds.minY),
            (anchors[0].minX, view.plotBounds.minX), (anchors[1].midX, view.plotBounds.midX), (anchors[2].maxX, view.plotBounds.maxX),
            (anchors[0].minY, view.chartBounds.maxY), (anchors[0].height, DS.Metrics.historyTimeGutter),
        ])
        XCTAssertGreaterThanOrEqual(view.chartBounds.minY - label.minY, ceil(DS.Font.caption.pointSize))

        let formatter = MetricFormatter(locale: Locale(identifier: "en_US_POSIX"), units: DisplayUnits(temperature: .celsius))
        for (peak, format, expected) in [(1.0, MetricFormat.ratio(fractionDigits: 0), "100%"), (5_000_000, .bytesPerSecond, "5.0 MB/s"), (200_000, .bytesPerSecond, "200 KB/s"), (100, .temperature, "100°"), (50, .power, "50.0 W")] {
            let text = formatter.string(value: peak, format: format)
            XCTAssertTrue(text == expected && TextDraw.width(text, font: DS.Font.caption) <= label.width, text)
        }
        let columns = max(1, Int(view.chartBounds.width / DS.Metrics.barPitch)), pitch = view.chartBounds.width / CGFloat(columns)
        let barWidth = min(pitch, max(1, pitch * DS.Metrics.barWidthRatio)), first = view.chartBounds.minX + (pitch - barWidth) / 2, last = first + CGFloat(columns - 1) * pitch + barWidth
        XCTAssertTrue(first >= view.plotBounds.minX && last <= view.plotBounds.maxX + 0.5 && abs(view.plotBounds.maxX - last) <= pitch)

        for language in [AppLanguage.english, .simplifiedChinese] {
            U.withLanguage(language) {
                let names = [L10n.shared.text("metric.network.transmit"), L10n.shared.text("metric.network.receive")], values = ["9 KB/s", "149 KB/s"]
                for panelWidth in [272.0, 301.0] {
                    let rect = NSRect(x: 0, y: 0, width: panelWidth - DS.Metrics.historyPlotInset * 2, height: DS.Metrics.historyLegendHeight)
                    let cols = HistoryPanelView.legendColumns(names: names, values: values, in: rect)
                    XCTAssertTrue(cols.count == 2 && cols[0].column.maxX <= cols[1].column.minX && cols.enumerated().allSatisfy {
                        $1.name.width >= TextDraw.width(names[$0], font: DS.Font.body) && $1.value.width >= TextDraw.width(values[$0], font: DS.Font.blockLegendValue) && rect.contains($1.column)
                    })
                }
            }
        }
        XCTAssertGreaterThanOrEqual(mirrored.plotBounds.maxY + DS.Metrics.historyLegendGap - (mirrored.chartBounds.maxY + DS.Metrics.historyTimeGutter), 6)
    }
}

/// History range selector availability and disabled window reason labels.
@MainActor
final class HistoryWindowAvailabilityTests: XCTestCase {
    func testRangeAvailabilityDisablesUnavailableWindowsAndKeepsDefaultEnabled() throws {
        func card(available: @escaping (HistoryWindow) -> Bool) -> HistoryPanelView {
            HistoryPanelView(title: L10n.shared.text("metric.cpu.title"), reading: ChartReading(), window: .hour, scaleMaximum: nil, rangeAvailability: available)
        }
        let view = card { $0 != .hour }, hour = try XCTUnwrap(view.rangeItem(.hour)), minute = try XCTUnwrap(view.rangeItem(.minute))
        XCTAssertTrue(!hour.isEnabled && hour.title.contains(L10n.shared.text("history.window.unavailable"))
                      && minute.isEnabled && minute.title == L10n.shared.text(HistoryWindow.minute.selectorKey) && view.historyWindow == .hour
                      && HistoryWindow.allCases.allSatisfy { card { _ in true }.rangeItem($0)?.isEnabled == true })
    }
}
