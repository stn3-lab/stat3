import AppKit
import XCTest
@testable import Stat3UI
import Stat3Charts
import Stat3Model
import Stat3Sources

/// The third-level history view uses columns: a single series is a column chart, several
/// same-unit series stack, and the disk / network pairs mirror. These tests pin the row-to-chart
/// contract and the paired card's two sides + legend.
@MainActor
final class HistoryChartRenderTests: XCTestCase {
    private typealias U = UITestSupport
    private typealias RGB = (r: Int, g: Int, b: Int)
    private typealias Pixel = (x: Int, y: Int, r: Int, g: Int, b: Int)

    private func bandwidthCard(
        chart: HistoryChartKind = .mirroredBars(.centered),
        upValue: Double = 8_000, downValue: Double = 2_000,
        upFreshness: Freshness? = nil, downFreshness: Freshness? = nil,
        scaleMaximum: Double? = nil, honorsFreshness: Bool = false
    ) -> (card: HistoryPanelView, up: ChartSeries, down: ChartSeries) {
        let up = series(BuiltinMetrics.networkIO, upValue, ["direction": "transmit"], freshness: upFreshness)
        let down = series(BuiltinMetrics.networkIO, downValue, ["direction": "receive"], freshness: downFreshness)
        let card = U.historyCard(title: L10n.shared.text("panel.network.bandwidth"), series: [up, down],
                                 scaleMaximum: scaleMaximum, chart: chart, honorsFreshness: honorsFreshness)
        return (card, up, down)
    }

    func testTheHistoryChartKindFollowsTheReferenceGrammar() throws {
        let disk = U.modulePanel(.disk, snapshot: U.diskSnapshot(includeSecondaryVolume: false, wave: true))
        let diskTarget = try XCTUnwrap(disk.detailTarget(row: try U.rowIndex("disk.activity", in: disk), line: nil))
        XCTAssertEqual(diskTarget.chart, .mirroredBars(.centered))
        XCTAssertEqual(diskTarget.refs.map { $0.attributes?["direction"] }, ["read", "write"])

        var settings = ModulePanelSettings.default(for: .disk)
        settings.diskActivityGraph = .separate
        let separate = U.modulePanel(.disk, snapshot: U.diskSnapshot(includeSecondaryVolume: false, wave: true), settings: settings)
        XCTAssertEqual(separate.detailTarget(row: try U.rowIndex("disk.activity", in: separate), line: nil)?.chart, .mirroredBars(.separate))

        let memory = U.modulePanel(.memory, snapshot: U.memorySnapshot(wave: false))
        let compTarget = try XCTUnwrap(memory.detailTarget(row: try U.rowIndex("memory.composition", in: memory), line: nil))
        XCTAssertEqual(compTarget.chart, .stackedBars)
        XCTAssertEqual(compTarget.scaleMaximum, 16_000_000_000)
    }

    func testThePairedHistoryCardDrawsEachDirectionOnItsOwnSide() throws {
        let (card, _, _) = bandwidthCard(), pixels = render(card)
        let upper = try XCTUnwrap(renderedColor(DS.Color.data(.secondary)))
        let lower = try XCTUnwrap(renderedColor(DS.Color.data(.primary)))
        XCTAssertTrue(contains(upper, in: pixels, y: 30..<Int(card.bounds.midY)), "the upper series draws above the centre rule")
        XCTAssertTrue(contains(lower, in: pixels, y: Int(card.bounds.midY)..<170), "the lower series draws below the centre rule")
        XCTAssertFalse(contains(upper, in: pixels, y: Int(card.bounds.midY)..<170), "the two directions do not share a side")
    }

    func testPairedHistorySingleLiveArmDrawsOnlyItsOwnHalf() throws {
        let stale: Freshness = .stale(lastSeen: Date().addingTimeInterval(-3_600), reason: .sourceStopped)
        let unavailable: Freshness = .unavailable(reason: .noData)
        let upper = try XCTUnwrap(renderedColor(DS.Color.data(.secondary)))
        let lower = try XCTUnwrap(renderedColor(DS.Color.data(.primary)))

        for style in [MirroredGraphStyle.centered, .separate] {
            let arms: [(liveIsUp: Bool, up: Double, down: Double, upF: Freshness?, downF: Freshness?)] = [
                (true, 12_000, 200_000, nil, stale),
                (false, 200_000, 12_000, unavailable, nil),
            ]
            for arm in arms {
                let (card, _, _) = bandwidthCard(chart: .mirroredBars(style), upValue: arm.up, downValue: arm.down,
                                                 upFreshness: arm.upF, downFreshness: arm.downF, honorsFreshness: true)
                let midY = Int(card.chartBounds.midY)
                let upRange = Int(card.chartBounds.minY)..<(midY - 1), downRange = (midY + 2)..<Int(card.chartBounds.maxY)
                let pixels = render(card)
                XCTAssertEqual(contains(upper, in: pixels, y: upRange), arm.liveIsUp, "\(style): upper half upper ink")
                XCTAssertFalse(contains(lower, in: pixels, y: upRange), "\(style): no lower color in upper half")
                XCTAssertEqual(contains(lower, in: pixels, y: downRange), !arm.liveIsUp, "\(style): lower half lower ink")
                XCTAssertFalse(contains(upper, in: pixels, y: downRange), "\(style): no upper color in lower half")
                XCTAssertEqual(card.legendReadouts[0].value == MetricFormatter.missing, !arm.liveIsUp)
                XCTAssertEqual(card.legendReadouts[1].value == MetricFormatter.missing, arm.liveIsUp)
            }
        }

        let (stackedUp, _, _) = bandwidthCard(chart: .mirroredBars(.stacked), downFreshness: stale, honorsFreshness: true)
        let stackedRange = Int(stackedUp.chartBounds.minY)..<Int(stackedUp.chartBounds.maxY)
        XCTAssertTrue(contains(upper, in: render(stackedUp), y: stackedRange))
        let (stackedDown, _, _) = bandwidthCard(chart: .mirroredBars(.stacked), upFreshness: unavailable, honorsFreshness: true)
        XCTAssertTrue(contains(lower, in: render(stackedDown), y: stackedRange))
    }

    func testMirroredAxisScaleMatchesDrawnBarScaleAcrossStyles() throws {
        let (separateEqual, eqUp, eqDown) = bandwidthCard(chart: .mirroredBars(.separate), upValue: 100_000, downValue: 100_000)
        let eqPair = BarScale.pair(up: eqUp, down: eqDown, window: separateEqual.historyWindow.seconds)
        let eqStacked = BarScale.stacked([eqUp, eqDown], window: separateEqual.historyWindow.seconds)
        XCTAssertGreaterThan(eqStacked, max(eqPair.up, eqPair.down))

        let eqScales = separateEqual.resolvedScales()
        XCTAssertEqual([eqScales.up, eqScales.down, eqScales.axis], [eqPair.up, eqPair.down, max(eqPair.up, eqPair.down)])
        XCTAssertNotEqual(eqScales.axis, eqStacked)

        let labelBand = HistoryPanelView.scaleLabelRect(in: separateEqual.plotBounds)
        let (expectedCard, _, _) = bandwidthCard(chart: .mirroredBars(.separate), upValue: 100_000, downValue: 100_000, scaleMaximum: eqScales.axis)
        let (stackedCard, _, _) = bandwidthCard(chart: .mirroredBars(.separate), upValue: 100_000, downValue: 100_000, scaleMaximum: eqStacked)
        let actualGrid = try XCTUnwrap(U.rasterizeRGBA(separateEqual, opaqueBackground: .white))
        let expectedGrid = try XCTUnwrap(U.rasterizeRGBA(expectedCard, opaqueBackground: .white))
        let stackedGrid = try XCTUnwrap(U.rasterizeRGBA(stackedCard, opaqueBackground: .white))
        let s = actualGrid.scale
        let xs = max(0, Int(floor(labelBand.minX * s)))...min(actualGrid.width - 1, Int(ceil(labelBand.maxX * s)) - 1)
        let ys = max(0, Int(floor(labelBand.minY * s)))...min(actualGrid.height - 1, Int(ceil(labelBand.maxY * s)) - 1)
        XCTAssertEqual(actualGrid.differingPixelCount(from: expectedGrid, xRange: xs, yRange: ys), 0)
        XCTAssertGreaterThan(actualGrid.differingPixelCount(from: stackedGrid, xRange: xs, yRange: ys), 0)

        let (separateSkewed, skUp, skDown) = bandwidthCard(chart: .mirroredBars(.separate), upValue: 8_000, downValue: 200_000)
        let skPair = BarScale.pair(up: skUp, down: skDown, window: separateSkewed.historyWindow.seconds), skScales = separateSkewed.resolvedScales()
        XCTAssertEqual([skScales.up, skScales.down, skScales.axis], [skPair.up, skPair.down, max(skPair.up, skPair.down)])

        let (centered, cUp, cDown) = bandwidthCard(chart: .mirroredBars(.centered), upValue: 8_000, downValue: 200_000)
        let cPair = BarScale.pair(up: cUp, down: cDown, window: centered.historyWindow.seconds), cScales = centered.resolvedScales()
        XCTAssertEqual([cScales.axis, cScales.up, cScales.down], [cPair.combined, cPair.combined, cPair.combined])

        let stale: Freshness = .stale(lastSeen: Date().addingTimeInterval(-3_600), reason: .sourceStopped)
        let (downOnly, _, dLive) = bandwidthCard(chart: .mirroredBars(.separate), upValue: 500_000, downValue: 8_000, upFreshness: stale, honorsFreshness: true)
        let dOnlyPair = BarScale.pair(up: [], down: dLive.points, window: downOnly.historyWindow.seconds)
        XCTAssertEqual([downOnly.resolvedScales().axis, downOnly.resolvedScales().down], [dOnlyPair.down, dOnlyPair.down])
    }

    func testTheMemoryCompositionCardUsesTheMetricsGroupName() throws {
        let memory = U.modulePanel(.memory, snapshot: U.memorySnapshot(wave: false))
        let composition = try U.rowIndex("memory.composition", in: memory)
        let target = try XCTUnwrap(memory.detailTarget(row: composition, line: nil))
        XCTAssertEqual(target.title, L10n.shared.text("popup.memory"))
        XCTAssertNotEqual(target.title, L10n.shared.text(memory.rows[composition].title))
        XCTAssertEqual(target.refs.count, 3)
        XCTAssertEqual(target.chart, .stackedBars)
    }

    func testTheHistoryLegendNamesBothSeriesAndTheirLatestReading() throws {
        let (card, up, down) = bandwidthCard(), readouts = card.legendReadouts
        XCTAssertEqual(readouts.count, 2)
        let components = try XCTUnwrap(BuiltinMetrics.display(for: BuiltinMetrics.networkIO.name)?.components)
        for (i, (key, s)) in [("transmit", up), ("receive", down)].enumerated() {
            XCTAssertEqual(readouts[i].name, L10n.shared.text(try XCTUnwrap(components.first { $0.key == key }).title))
            XCTAssertEqual(readouts[i].value, MetricFormatter().string(value: try XCTUnwrap(s.points.last?.value), format: s.display.format))
        }
        let empty = U.historyCard(title: L10n.shared.text("panel.network.bandwidth"), chart: .mirroredBars(.centered))
        XCTAssertEqual(empty.legendReadouts.map(\.value), [MetricFormatter.missing, MetricFormatter.missing])
    }

    func testLegendReadoutsUseReadingTextForNonFiniteAndStaleSeries() {
        let now = U.referenceDate
        let nonFiniteUp = U.networkIO("transmit", points: [(-2, 10_000), (0, .nan)], at: now)
        let latestOnlyDown = ChartSeries(
            key: SeriesKey(metric: MetricIdentity(source: "local", resource: "local", name: BuiltinMetrics.networkIO.name), attributes: ["direction": "receive"]),
            display: BuiltinMetrics.networkIO.display, points: [], latest: ChartPoint(timestamp: now, value: 4_000),
            freshness: .fresh(receivedAt: now), expectedInterval: 1
        )
        let card = U.historyCard(title: L10n.shared.text("panel.network.bandwidth"), series: [nonFiniteUp, latestOnlyDown], chart: .mirroredBars(.centered), honorsFreshness: false)
        XCTAssertEqual(card.legendReadouts.map(\.value), [MetricFormatter.missing, MetricFormatter.shared.string(value: 4_000, format: BuiltinMetrics.networkIO.display.format)])
    }

    /// CPU history stacks user under system: user (primary) sits on the axis and system (secondary) on top.
    func testTheStackedCardDrawsTheFirstSeriesAtTheBaseline() throws {
        let card = U.historyCard(title: L10n.shared.text("metric.cpu.title"),
                                 series: [series(BuiltinMetrics.cpuUser, 0.30), series(BuiltinMetrics.cpuSystem, 0.10)],
                                 scaleMaximum: 1, chart: .stackedBars)
        let pixels = render(card)
        let lowerYs = matchingYs(try XCTUnwrap(renderedColor(DS.Color.data(.primary))), in: pixels, y: 45..<200)
        let upperYs = matchingYs(try XCTUnwrap(renderedColor(DS.Color.data(.secondary))), in: pixels, y: 45..<200)
        XCTAssertFalse(lowerYs.isEmpty, "user ink is drawn")
        XCTAssertFalse(upperYs.isEmpty, "system ink is drawn")
        XCTAssertLessThan(try XCTUnwrap(upperYs.min()), try XCTUnwrap(lowerYs.min()))
        XCTAssertLessThan(Double(upperYs.reduce(0, +)) / Double(upperYs.count), Double(lowerYs.reduce(0, +)) / Double(lowerYs.count))
    }

    func testTheRangeSelectorUsesTheCompactWindowNames() throws {
        let (card, _, _) = bandwidthCard()
        card.layoutSubtreeIfNeeded()
        let picker = try XCTUnwrap(U.views(of: HistoryRangeControl.self, in: card).first)
        XCTAssertEqual(picker.frame.maxX, card.bounds.width - 16, accuracy: 0.5)
        XCTAssertTrue(picker.frame.maxY <= 32 && picker.frame.minY >= 8)
        XCTAssertEqual(picker.rangeMenu.items.map(\.title), HistoryWindow.allCases.map { L10n.shared.text($0.selectorKey) })
        XCTAssertTrue(HistoryWindow.allCases.allSatisfy { $0.selectorKey != $0.titleKey }
                      && picker.accessibilityLabel() == L10n.shared.text("history.range.label")
                      && picker.accessibilityValue() as? String == L10n.shared.text(HistoryWindow.hour.selectorKey))
        picker.selectedWindow = .day
        XCTAssertTrue(picker.accessibilityValue() as? String == L10n.shared.text(HistoryWindow.day.selectorKey)
                      && DS.Metrics.legendDot == 9 && card.headerColor == DS.Color.label)
    }

    func testTheHistoryCardDrawsGridlinesAndAxisLabelsAcrossEveryWindow() throws {
        let upper = series(BuiltinMetrics.networkIO, 8_000, ["direction": "transmit"]), chartLeft = DS.Metrics.historyPlotInset, chartRight = HistoryPanelView.preferredSize.width - 16
        for (window, startKey, startCount, midKey, midCount): (HistoryWindow, LocalizationKey, Int, LocalizationKey, Int) in [
            (.hour, "history.axis.ago.hours", 1, "history.axis.ago.minutes", 30),
            (.day, "history.axis.ago.hours", 24, "history.axis.ago.hours", 12),
            (.week, "history.axis.ago.days", 7, "history.axis.ago.days", 3),
        ] {
            let grid = try XCTUnwrap(U.rasterizeRGBA(U.historyCard(title: L10n.shared.text("panel.network.bandwidth"), series: [upper], window: window), opaqueBackground: .white))
            let scale = max(1, Int(grid.scale.rounded())), minPX = max(0, Int(chartLeft) * scale), maxPX = min(grid.width - 1, Int(chartRight) * scale)
            var gridRows = 0
            for py in stride(from: 0, to: grid.height, by: scale) {
                let neutral = stride(from: minPX, through: maxPX, by: scale).count { px in
                    let p = grid.rgba(x: px, y: py)
                    return abs(p.r - p.g) <= 2 && abs(p.g - p.b) <= 2 && p.r >= 180 && p.r <= 248
                }
                if neutral > 40 { gridRows += 1 }
            }
            let anchors = HistoryPanelView.timeAnchors(for: window)
            XCTAssertTrue(gridRows >= 3 && grid.height > 200 * scale && grid.width > (Int(chartLeft) + 60) * scale
                          && anchors.start == L10n.shared.text(startKey, count: startCount) && anchors.mid == L10n.shared.text(midKey, count: midCount) && anchors.start != anchors.mid, window.rawValue)
        }
    }

    func testSensorHistoriesTitleTheirFullScaleInsteadOfTheSeriesName() throws {
        try U.withUnits(DisplayUnits(temperature: .celsius)) {
            let now = U.referenceDate
            let panel = U.modulePanel(.sensors, snapshot: U.snapshot([U.series(BuiltinMetrics.temperature, 63, attributes: ["sensor": "airflow"], resource: "host", at: now), U.series(BuiltinMetrics.fanSpeed, 1_200, attributes: ["fan": "0"], resource: "host", at: now)], hostResource: "host", at: now), settings: ModulePanelSettings(processCount: 0, sensorsDisplayMode: .all))
            let tempRow = try U.rowIndex("sensors.temperature", in: panel)
            for line: Int? in [nil, 0] {
                let t = try XCTUnwrap(panel.detailTarget(row: tempRow, line: line))
                XCTAssertTrue(t.scaleHeader && PopupPanels.scaleHeaderText(for: t) == "100°")
            }
            let fanTarget = try XCTUnwrap(panel.detailTarget(row: try U.rowIndex("sensors.fans", in: panel), line: 0))
            let lineTarget = try XCTUnwrap(panel.detailTarget(row: tempRow, line: 0))
            let card = HistoryPanelView(title: lineTarget.title, reading: ChartReading(), window: .hour, scaleMaximum: lineTarget.scaleMaximum, scaleHeaderText: PopupPanels.scaleHeaderText(for: lineTarget))
            XCTAssertTrue(!fanTarget.scaleHeader && PopupPanels.scaleHeaderText(for: fanTarget) == nil && card.headerText == "100°" && card.headerColor == DS.Color.label)
        }
    }

    // MARK: - Helpers

    private func renderedColor(_ color: NSColor) -> RGB? {
        var resolved: NSColor?
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) }
        return resolved.map { (Int(($0.redComponent * 255).rounded()), Int(($0.greenComponent * 255).rounded()), Int(($0.blueComponent * 255).rounded())) }
    }
    private func matchingYs(_ wanted: RGB, in pixels: [Pixel], y range: Range<Int>) -> [Int] {
        pixels.compactMap { range.contains($0.y) && abs($0.r - wanted.r) <= 2 && abs($0.g - wanted.g) <= 2 && abs($0.b - wanted.b) <= 2 ? $0.y : nil }
    }
    private func contains(_ wanted: RGB, in pixels: [Pixel], y range: Range<Int>) -> Bool { !matchingYs(wanted, in: pixels, y: range).isEmpty }

    private func render(_ view: NSView) -> [Pixel] {
        guard let grid = U.rasterizeRGBA(view) else {
            XCTFail("could not allocate a bitmap")
            return []
        }
        let scale = max(1, Int(grid.scale.rounded()))
        var pixels: [Pixel] = []
        for y in stride(from: 0, to: grid.height, by: scale) {
            for x in stride(from: 0, to: grid.width, by: scale) {
                let p = grid.rgba(x: x, y: y)
                if p.a > 230 { pixels.append((x / scale, y / scale, p.r, p.g, p.b)) }
            }
        }
        return pixels
    }

    private func series(_ metric: BuiltinMetric, _ value: Double, _ attributes: MetricAttributes = [:], freshness: Freshness? = nil) -> ChartSeries {
        let wave = U.waveSeries(metric, value, attributes: attributes, count: 60, step: 10)
        guard let freshness else { return wave }
        return U.series(metric, points: wave.points, attributes: attributes, at: wave.points.last?.timestamp ?? Date(), freshness: freshness, expectedInterval: wave.expectedInterval)
    }
}
