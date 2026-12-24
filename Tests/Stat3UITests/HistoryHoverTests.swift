import AppKit
import XCTest
@testable import Stat3Charts
import Stat3Model
import Stat3Sources
@testable import Stat3UI

@MainActor
final class HistoryHoverTests: XCTestCase {
    private typealias U = UITestSupport
    private let plot = NSRect(x: 100, y: 20, width: 391, height: 200)

    private func hoverLayout(x: CGFloat, y: CGFloat = 120, width: CGFloat = 99, height: CGFloat = 69,
                             in rect: NSRect? = nil, minY: CGFloat? = nil, maxY: CGFloat? = nil) -> HistoryHoverLayout {
        HistoryHoverLayout(plot: rect ?? plot, cursor: NSPoint(x: x, y: y), boxWidth: width, boxHeight: height, minY: minY, maxY: maxY)
    }
    private func sendMove(to viewPoint: NSPoint, in view: HistoryPanelView, window: NSWindow) throws {
        try U.sendWindowMouse(.mouseMoved, to: view, at: view.convert(viewPoint, to: nil), windowNumber: window.windowNumber)
    }
    private func darkPixelCount(in view: NSView) throws -> Int {
        try XCTUnwrap(U.rasterizeRGBA(view, appearance: .aqua)).count { $0.a > 230 && $0.r < 13 && $0.g < 13 && $0.b < 13 }
    }

    func testHoverLayoutPlacementFlippingClampingAndLegendBounds() {
        let right = hoverLayout(x: 180)
        XCTAssertTrue(right.ruleX == 180 && right.box == NSRect(x: 187, y: plot.minY, width: 99, height: 69))

        let flipped = hoverLayout(x: 480)
        XCTAssertTrue(flipped.box.maxX == 473 && flipped.box.minY == plot.minY)

        let inset = hoverLayout(x: 600, width: 500)
        XCTAssertTrue(inset.box.minX == plot.minX + DS.Metrics.hoverBoxInset && inset.ruleX == plot.maxX)

        // Long paired legend labels stay bounded inside the card without overlapping.
        let legendRect = NSRect(x: 0, y: 0, width: 220, height: DS.Metrics.historyLegendHeight)
        let columns = HistoryPanelView.legendColumns(names: ["Very Long Upstream Metric Label", "Very Long Downstream Metric Label"], values: ["123.4 MB/s", "987.6 MB/s"], in: legendRect)
        XCTAssertTrue(columns.count == 2 && legendRect.contains(columns[0].column) && legendRect.contains(columns[1].column) && columns[0].column.maxX <= columns[1].column.minX)

        // Hover box stays above maxY (clearing the paired legend below the plot).
        let clamped = hoverLayout(x: 80, y: 60, width: 90, in: NSRect(x: 10, y: 50, width: 200, height: 50), minY: 34, maxY: 110)
        XCTAssertTrue(clamped.box.maxY <= 110 && clamped.box.minY >= 34)

        // Hover readout values use tabular digits so digits do not jitter across samples.
        XCTAssertEqual(TextDraw.size("11.1%", font: HistoryPanelView.hoverValueFont).width,
                       TextDraw.size("88.8%", font: HistoryPanelView.hoverValueFont).width, accuracy: 0.01)
    }

    func testLegendColumnsKeepColGapAndMouseMovedOutsideChartRectSkipsRepaint() throws {
        // Construct a rect just narrower than naturals[0] + naturals[1] + 8pt so the fit check must split with colGap.
        let names = ["Upload Rate", "Download Rate"], values = ["12.4 MB/s", "34.5 MB/s"]
        let wide = HistoryPanelView.legendColumns(names: names, values: values, in: NSRect(x: 0, y: 0, width: 400, height: 16))
        let tight = HistoryPanelView.legendColumns(names: names, values: values, in: NSRect(x: 0, y: 0, width: wide[0].column.width + wide[1].column.width + 2, height: 16))
        XCTAssertGreaterThanOrEqual(tight[1].column.minX - tight[0].column.maxX, 8 - 0.01, "paired legend columns must keep the 8pt colGap and never touch")

        let view = U.historyCard(title: "CPU", series: [U.panelWaveSeries(BuiltinMetrics.cpuUser, 0.35, at: U.referenceDate)])
        let window = U.hostWindow(for: view)
        try sendMove(to: NSPoint(x: view.chartBounds.midX, y: view.chartBounds.midY), in: view, window: window)
        XCTAssertTrue(view.hoverPoint != nil && view.hoverRepaintCount == 1)

        // Move into plotBounds outside chartBounds (scale band) -> clears active hover once, then skips repaints.
        try sendMove(to: NSPoint(x: view.plotBounds.midX, y: view.plotBounds.minY + 1), in: view, window: window)
        XCTAssertTrue(view.hoverPoint == nil && view.hoverRepaintCount == 2)
        for pt in [NSPoint(x: view.plotBounds.midX + 5, y: view.plotBounds.minY + 1), NSPoint(x: view.plotBounds.midX, y: view.plotBounds.maxY - 1)] {
            try sendMove(to: pt, in: view, window: window)
        }
        XCTAssertTrue(view.hoverPoint == nil && view.hoverRepaintCount == 2, "mouseMoved outside chartRect must not repaint once hover is cleared")
    }

    func testTinyBoundsAndExtremeHoverTimestampsStayNonNegativeAndSafe() {
        let layout = hoverLayout(x: 5, y: 5, width: -10, height: -4, in: NSRect(x: 10, y: 10, width: -20, height: -5))
        XCTAssertTrue(layout.box.width >= 0 && layout.box.height >= 0)

        let view = U.historyCard(title: "Disk", showsDiskTotals: true)
        for size in [NSSize.zero, NSSize(width: 4, height: 4)] {
            view.frame = NSRect(origin: .zero, size: size)
            view.layoutSubtreeIfNeeded()
            XCTAssertTrue([view.plotBounds.width, view.plotBounds.height, view.chartBounds.width, view.chartBounds.height,
                           HistoryPanelView.scaleLabelRect(in: view.plotBounds).width].allSatisfy { $0 >= 0 }
                          && HistoryPanelView.timeAnchorRects(in: view.chartBounds).allSatisfy { $0.width >= 0 })
        }
        XCTAssertNotNil(U.renderBitmap(view))

        let now = U.referenceDate
        let overflowSeries = U.series(BuiltinMetrics.cpuUser, points: [
            ChartPoint(timestamp: Date(timeIntervalSinceReferenceDate: -.greatestFiniteMagnitude), value: 0.2),
            ChartPoint(timestamp: Date(timeIntervalSinceReferenceDate: .greatestFiniteMagnitude), value: 0.4),
            ChartPoint(timestamp: now, value: 0.5),
        ], at: now, expectedInterval: 2)
        XCTAssertNil(HistoryPanelView.hoverDistance(Date(timeIntervalSinceReferenceDate: -.greatestFiniteMagnitude), to: Date(timeIntervalSinceReferenceDate: .greatestFiniteMagnitude)))
        XCTAssertNil(HistoryPanelView.nearestPoint(in: [overflowSeries], to: Date(timeIntervalSinceReferenceDate: .infinity)))
        XCTAssertEqual(HistoryPanelView.nearestPoint(in: [overflowSeries], to: now.addingTimeInterval(1))?.timestamp, now)
    }

    func testDayAndWeekRollupHoverToleranceIgnoresSmallerRawExpectedInterval() throws {
        let now = Date()
        let daySeries = U.series(BuiltinMetrics.cpuUser, points: (0..<24).map { ChartPoint(timestamp: now.addingTimeInterval(-Double(24 - $0) * 60), value: 0.45) }, at: now, expectedInterval: 2)
        let weekSeries = U.series(BuiltinMetrics.cpuUser, points: (0..<24).map { ChartPoint(timestamp: now.addingTimeInterval(-Double(24 - $0) * 3600), value: 0.45) }, at: now, expectedInterval: 2)
        XCTAssertGreaterThanOrEqual(HistoryPanelView.hoverTolerance(for: [daySeries], window: .day), 90, "24h rollup (60s cadence) must not be throttled by a 2s raw expectedInterval")
        XCTAssertGreaterThanOrEqual(HistoryPanelView.hoverTolerance(for: [weekSeries], window: .week), 5400, "7d rollup (3600s cadence) must not be throttled by a 2s raw expectedInterval")

        // Hover mid-bucket between two 60s samples on a .day plot and verify the dark tooltip box renders.
        let denseDay = U.series(BuiltinMetrics.cpuUser, points: (0..<1440).map { ChartPoint(timestamp: now.addingTimeInterval(-Double(1440 - $0) * 60), value: 0.5) }, at: now, expectedInterval: 2)
        let view = U.historyCard(title: "CPU", series: [denseDay], window: .day)
        view.appearance = NSAppearance(named: .aqua)
        let window = U.hostWindow(for: view)
        defer { window.close() }
        let baseline = try darkPixelCount(in: view)
        try sendMove(to: NSPoint(x: view.chartBounds.maxX - view.chartBounds.width * CGFloat(90.0 / HistoryWindow.day.seconds), y: view.chartBounds.midY), in: view, window: window)
        XCTAssertGreaterThan(try darkPixelCount(in: view) - baseline, 400, "mid-bucket hover on a 24h rollup plot must draw the black hover tooltip box")
    }

    func testHoverIgnoresPreWindowRingPointsOutsidePlottedRange() throws {
        let now = Date(), start = now.addingTimeInterval(-HistoryWindow.minute.seconds)
        let preWindow = (-65 ... -61).map { ChartPoint(timestamp: now.addingTimeInterval(Double($0)), value: 0.9) }
        let recent = (-8 ... -1).map { ChartPoint(timestamp: now.addingTimeInterval(Double($0)), value: 0.4) }
        let series = U.series(BuiltinMetrics.cpuUser, points: preWindow + recent, at: now, expectedInterval: 2)

        XCTAssertEqual(HistoryPanelView.nearestPoint(in: [series], to: start.addingTimeInterval(0.5), within: start...now)?.timestamp, recent.first?.timestamp)
        XCTAssertNil(HistoryPanelView.nearestPoint(in: [U.series(BuiltinMetrics.cpuUser, points: preWindow, at: now)], to: start.addingTimeInterval(0.5), within: start...now))

        let view = U.historyCard(title: "CPU", series: [series], window: .minute), window = U.hostWindow(for: view)
        defer { window.close() }
        let baselineDark = try darkPixelCount(in: view)

        try sendMove(to: NSPoint(x: view.chartBounds.minX + 1, y: view.chartBounds.midY), in: view, window: window)
        XCTAssertLessThan(try darkPixelCount(in: view) - baselineDark, 50, "empty left edge must not snap to pre-window samples outside [start, end]")

        try sendMove(to: NSPoint(x: view.chartBounds.maxX - 4, y: view.chartBounds.midY), in: view, window: window)
        XCTAssertGreaterThan(try darkPixelCount(in: view) - baselineDark, 400, "populated right edge must still draw the hover tooltip")
    }

    func testHistoryCardAnchorsBarsToNowAndPanelDetailTargetDistinguishesInterfaces() throws {
        let now = Date(), leftHalf = (0..<30).map { ChartPoint(timestamp: now.addingTimeInterval(-3_500 + Double($0) * 50), value: 0.85) }
        let view = U.historyCard(title: "CPU", series: [U.series(BuiltinMetrics.cpuUser, points: leftHalf, at: now, expectedInterval: 50)], window: .hour, scaleMaximum: 1)
        let grid = try XCTUnwrap(U.rasterizeRGBA(view, opaqueBackground: .white)), chart = view.chartBounds
        func coloredPixels(x: CGFloat, width: CGFloat) -> Int {
            grid.count(in: NSRect(x: x, y: chart.minY, width: width, height: chart.height - 4)) { max(abs($0.r - $0.g), max(abs($0.g - $0.b), abs($0.r - $0.b))) > 20 }
        }
        XCTAssertGreaterThan(coloredPixels(x: chart.minX + 4, width: chart.width * 0.45 - 4), 50, "samples from the first half of the window must draw in the left half")
        XCTAssertEqual(coloredPixels(x: chart.minX + chart.width * 0.65, width: chart.width * 0.35 - 2), 0, "bars must anchor to Now rather than stretching into the silent right edge")

        // PanelDetailTarget.== must distinguish two interfaces even when title/refs match, while ignoring live address churn.
        let target0A = PanelDetailTarget(title: "Ethernet", refs: [], scaleMaximum: nil, interface: U.iface("en0", service: "Ethernet", ip: "10.0.0.2"))
        let target0B = PanelDetailTarget(title: "Ethernet", refs: [], scaleMaximum: nil, interface: U.iface("en0", service: "Ethernet", ip: "10.0.0.9"))
        let target1 = PanelDetailTarget(title: "Ethernet", refs: [], scaleMaximum: nil, interface: U.iface("en1", service: "Ethernet", ip: "10.0.0.3"))
        XCTAssertEqual(target0A, target0B, "live address updates on the same interface stay equal")
        XCTAssertNotEqual(target0A, target1, "switching between two interfaces must not be dropped as equal")
    }

    func testNearestPointBinarySearchHandlesDenseSeriesRangesBoundariesAndTies() {
        let base = U.referenceDate
        let pointsA = (0..<1_000).map { ChartPoint(timestamp: base.addingTimeInterval(Double($0) * 2), value: Double($0)) }
        let pointsB = (0..<1_000).map { ChartPoint(timestamp: base.addingTimeInterval(Double($0) * 2 + 1), value: Double($0) + 0.5) }
        let seriesA = U.series(BuiltinMetrics.cpuUser, points: pointsA, at: base.addingTimeInterval(2_000))
        let seriesB = U.series(BuiltinMetrics.cpuSystem, points: pointsB, at: base.addingTimeInterval(2_000))

        // Exact hit, before first, after last, and midpoint tie (earlier timestamp wins).
        XCTAssertEqual(HistoryPanelView.nearestPoint(in: [seriesA], to: base.addingTimeInterval(500))?.value, 250)
        XCTAssertEqual(HistoryPanelView.nearestPoint(in: [seriesA], to: base.addingTimeInterval(-100))?.value, 0)
        XCTAssertEqual(HistoryPanelView.nearestPoint(in: [seriesA], to: base.addingTimeInterval(9_999))?.value, 999)
        XCTAssertEqual(HistoryPanelView.nearestPoint(in: [seriesA], to: base.addingTimeInterval(101))?.value, 50, "equidistant midpoint must pick earlier point")
        XCTAssertEqual(HistoryPanelView.nearestPoint(in: [seriesA], to: base.addingTimeInterval(101.1))?.value, 51)

        // Closed subrange filtering excludes out-of-range neighbors even when closer.
        let window = base.addingTimeInterval(200)...base.addingTimeInterval(400)
        XCTAssertEqual(HistoryPanelView.nearestPoint(in: [seriesA], to: base.addingTimeInterval(190), within: window)?.value, 100)
        XCTAssertEqual(HistoryPanelView.nearestPoint(in: [seriesA], to: base.addingTimeInterval(410), within: window)?.value, 200)
        XCTAssertNil(HistoryPanelView.nearestPoint(in: [seriesA], to: base.addingTimeInterval(300), within: base.addingTimeInterval(5_000)...base.addingTimeInterval(6_000)))

        // Multi-series picks the closest point across all series.
        XCTAssertEqual(HistoryPanelView.nearestPoint(in: [seriesA, seriesB], to: base.addingTimeInterval(501.2))?.value, 250.5)
        XCTAssertEqual(HistoryPanelView.nearestPoint(in: [seriesA, seriesB], to: base.addingTimeInterval(500.2))?.value, 250)
        XCTAssertNil(HistoryPanelView.nearestPoint(in: [seriesA], to: Date(timeIntervalSinceReferenceDate: .nan)))
    }
}
