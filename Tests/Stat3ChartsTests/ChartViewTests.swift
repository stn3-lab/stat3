import AppKit
import XCTest
@testable import Stat3Charts
import Stat3Model

@MainActor
final class ChartViewTests: XCTestCase {
    private typealias C = ChartsTestSupport
    private let now = C.referenceDate

    func testTheRingValueFollowsTheReferencesTypeScale() {
        let large = RingChartView.ringValueFont(diameter: 96, text: "42%")
        XCTAssertEqual(large.pointSize, 26.2, accuracy: 0.1)
        XCTAssertEqual(NSFontManager.shared.weight(of: large), NSFontManager.shared.weight(of: .systemFont(ofSize: 26, weight: .light)),
                       "ring digits use light weight, not medium")
        XCTAssertLessThan(RingChartView.ringValueFont(diameter: 40, text: "42%").pointSize, large.pointSize)

        let runs = RingChartView.ringValueRuns(text: "42%", font: large)
        XCTAssertEqual(runs.map(\.text), ["42", "%"])
        XCTAssertEqual(runs[1].font.pointSize, 26.2 * 0.64, accuracy: 0.1)
        XCTAssertEqual(RingChartView.ringValueRuns(text: "1.06", font: large).count, 1, "only a trailing percent sign gets the smaller face")
        XCTAssertEqual(RingChartView.ringValueRuns(text: "%", font: large).count, 1, "a lone sign has no number to sit beside")

        // Tabular digits keep digit advances equal so live updates do not jitter horizontally.
        XCTAssertEqual(TextDraw.size("11%", font: large).width, TextDraw.size("88%", font: large).width, accuracy: 0.01)

        // Smooth width-based sizing: no abrupt 0.6x drop when moving from 4 to 5 characters.
        let p99 = RingChartView.ringValueFont(diameter: 72, text: "99%").pointSize
        let p100 = RingChartView.ringValueFont(diameter: 72, text: "100%").pointSize
        let p999 = RingChartView.ringValueFont(diameter: 72, text: "99.9%").pointSize
        let p1000 = RingChartView.ringValueFont(diameter: 72, text: "100.0%").pointSize
        XCTAssertTrue(p99 >= p100 && p100 >= p999 && p999 >= p1000)
        XCTAssertGreaterThan(p999 / p100, 0.75, "5-char value must scale smoothly without a 0.6x cliff")
    }

    func testReadingAvailabilityDrawingTypographyAndDialFit() throws {
        let fresh = reading(values: [0.4, 0.5], freshness: .fresh(receivedAt: now))
        let stale = reading(values: [0.4, 0.5], freshness: .stale(lastSeen: now, reason: .intervalMissed))
        XCTAssertTrue(fresh.isAvailable && !stale.isAvailable)
        XCTAssertEqual(fresh.primaryValue, 0.5)

        XCTAssertEqual(DS.Font.memoryRingValue.pointSize, 24)
        XCTAssertEqual(NSFontManager.shared.weight(of: DS.Font.memoryRingValue),
                       NSFontManager.shared.weight(of: .monospacedDigitSystemFont(ofSize: 24, weight: .medium)))
        XCTAssertEqual([DS.Font.sensorDialValue.pointSize, DS.Font.unitDialValue.pointSize], [17, 15])
        XCTAssertLessThan(DS.Font.unitDialValue.pointSize, DS.Font.sensorDialValue.pointSize,
                          "a unit-bearing value steps down to clear the inner tick ring")
        let ring = RingChartView(frame: NSRect(x: 0, y: 0, width: 96, height: 96))
        (ring.valueText, ring.valueFont) = ("2.01 GHz", DS.Font.unitDialValue)
        XCTAssertEqual(ring.valueFont?.pointSize, 15)

        let readings = [reading(values: [0.2, 0.4, 0.6], freshness: .fresh(receivedAt: now)),
                        reading(values: [], freshness: .unavailable(reason: .noData))]
        for view in [RingChartView(), PlotChartView(kind: .value), PlotChartView(kind: .sparkline), PlotChartView(kind: .line)] as [ChartView] {
            view.frame = NSRect(origin: .zero, size: view.intrinsicContentSize)
            for item in readings {
                view.reading = item
                XCTAssertNotNil(C.renderBitmap(view))
            }
        }

        for style in ChartStyle.allCases {
            for item in [(caption: "GPU", value: "1.04 GHz", detail: ""), (caption: "CPU", value: "54°", detail: "3.15 GHz")] {
                let fitted = RingChartView.centreText(diameter: 72, caption: item.caption, value: item.value, detail: item.detail, color: .labelColor, style: style)
                XCTAssertLessThanOrEqual(hypot(fitted.size.width / 2, fitted.size.height / 2) + 2, DialDraw.innerRadius(diameter: 72, style: style) + 0.001,
                                         "\(style): \(item.value) \(item.detail) must clear the inner tick tips")
            }
        }

        let tinyRing = RingChartView()
        (tinyRing.reading, tinyRing.reasonText) = (reading(values: [0.5], freshness: .fresh(receivedAt: now)), "Unavailable")
        for size in [NSSize(width: 1, height: 1), NSSize(width: 2, height: 2), NSSize(width: 2, height: 40)] {
            tinyRing.frame = NSRect(origin: .zero, size: size)
            let grid = try XCTUnwrap(C.rasterizeRGBA(tinyRing))
            XCTAssertEqual(alphaPixels(grid, threshold: 1), 0, "ring with size \(size) must bail before drawing")
        }
    }

    func testTheBarsChartLeavesAGapEmpty() throws {
        let view = PlotChartView(kind: .bars)
        view.reading = ChartReading(series: [C.series(points(20_000, value: 0.5, skipping: 20..<35))])
        let grid = try chartGrid(view), columns = barColumns(for: view.bounds.width)
        let layout = BarColumns.make(series: [view.reading!.primary!], columns: columns)
        for column in 0..<columns {
            XCTAssertEqual(columnInked(grid, column: column, columns: columns, width: view.bounds.width), layout.isFilled(column), "column \(column)")
        }
    }

    func testTheMirroredChartScalesBothHalvesAgainstOnePeak() throws {
        let low = points(30_000, value: 0.25), high = points(30_000, value: 0.75)
        let first = try inkHalves(up: low, down: high), second = try inkHalves(up: high, down: low)
        XCTAssertTrue(first.upper + first.lower > 0 && second.upper + second.lower > 0)
        XCTAssertGreaterThan(first.upper, second.upper)
        XCTAssertGreaterThan(second.lower, first.lower)
    }

    func testQuarterRingOrientationAndInjectedAppearance() throws {
        for (name, flipped) in [("unflipped", false), ("flipped", true)] {
            let view = C.DrawingProbeView(frame: NSRect(x: 0, y: 0, width: 80, height: 80), isFlipped: flipped) { bounds, isFlipped in
                let arc = NSBezierPath()
                RingGeometry.appendArc(to: arc, center: NSPoint(x: bounds.midX, y: bounds.midY),
                                       radius: min(bounds.width, bounds.height) / 2 - 6, offset: 0, sweep: 90, isFlipped: isFlipped)
                arc.stroke(color: .systemRed, width: 6, cap: .butt)
            }
            let counts = redQuadrants(try XCTUnwrap(C.rasterizeRGBA(view)))
            XCTAssertGreaterThan(counts.topRight, 5, "\(name): the arc is in the top-right")
            XCTAssertEqual([counts.topLeft, counts.bottomRight, counts.bottomLeft], [0, 0, 0], "\(name): arc stays inside top-right")
        }

        let originalTheme = DS.theme, originalStyle = DS.chartStyle
        defer { (DS.theme, DS.chartStyle) = (originalTheme, originalStyle) }
        (DS.theme, DS.chartStyle) = (.aurora, .fineTicks)

        let ring = RingChartView(frame: NSRect(x: 0, y: 0, width: 96, height: 96))
        ring.reading = reading(values: [0.8], freshness: .fresh(receivedAt: now))
        var appearance = ChartAppearance.default
        (appearance.theme, appearance.style, appearance.ringTrack) = (.ember, .pixelMatrix, .clear)
        ring.chartAppearance = appearance
        XCTAssertTrue(ring.chartAppearance.theme == .ember && ring.chartAppearance.style == .pixelMatrix)

        let injectedGrid = try XCTUnwrap(C.rasterizeRGBA(ring))
        XCTAssertGreaterThan(injectedGrid.countPixels(x: 0..<injectedGrid.width, y: 0..<injectedGrid.height) { injectedGrid.isRed(x: $0, y: $1, minAlpha: 128) }, 0,
                             "the ring's arc uses the injected theme's primary ink, not the global aurora indigo")
        XCTAssertTrue(DS.theme == .aurora && DS.chartStyle == .fineTicks, "painting with an injected appearance mutates no global")

        let injectedPNG = try png(ring)
        appearance.style = .fineTicks
        ring.chartAppearance = appearance
        XCTAssertNotEqual(injectedPNG, try png(ring), "the injected style, not DS.chartStyle, decides the tick language")
    }

    func testAsymmetricGapsAndSharedTimelineAlignment() throws {
        let stacked = PlotChartView(kind: .stackedBars)
        stacked.reading = ChartReading(series: [
            C.series(points(50_000, count: 10, value: 0.5), role: .primary),
            C.series(points(50_000, count: 10, value: 0.3, skipping: 3..<7), role: .secondary),
        ])
        let stackedGrid = try chartGrid(stacked)
        for column in 0..<10 {
            XCTAssertEqual(columnInked(stackedGrid, column: column, columns: 10, width: stacked.bounds.width), !(3..<7).contains(column),
                           "stacked column \(column) must stay empty when a constituent series is absent")
        }

        let mirrored = PlotChartView(kind: .mirroredBars)
        mirrored.reading = ChartReading(series: [
            C.series(points(55_000, count: 10, value: 50), format: .bytesPerSecond, role: .secondary),
            C.series(points(55_000, count: 10, value: 50, skipping: 3..<7), format: .bytesPerSecond, role: .primary),
        ])
        let mirroredGrid = try chartGrid(mirrored), columns = barColumns(for: mirrored.bounds.width), midY = mirroredGrid.height / 2
        for tick in 0..<10 {
            let col = columns - 10 + tick
            XCTAssertTrue(columnInked(mirroredGrid, column: col, columns: columns, width: mirrored.bounds.width, y: 4..<(midY - 4)), "upper series at tick \(tick)")
            XCTAssertEqual(columnInked(mirroredGrid, column: col, columns: columns, width: mirrored.bounds.width, y: (midY + 4)..<(mirroredGrid.height - 4)),
                           !(3..<7).contains(tick), "lower series must draw only where sampled at tick \(tick)")
        }

        let line = PlotChartView(kind: .line)
        line.reading = ChartReading(series: [C.series(points(60_000, count: 10, value: 0.8), role: .primary),
                                             C.series(points(60_000, count: 5, value: 0.2), role: .secondary)])
        let lineGrid = try chartGrid(line, width: 280, height: 90), yRange = (lineGrid.height * 2 / 3)..<(lineGrid.height - 2)
        XCTAssertGreaterThan(alphaPixels(lineGrid, x: (lineGrid.width / 10)..<(lineGrid.width * 4 / 10), y: yRange, threshold: 51), 0, "short series must draw where it has samples")
        XCTAssertEqual(alphaPixels(lineGrid, x: (lineGrid.width * 6 / 10)..<(lineGrid.width * 9 / 10), y: yRange, threshold: 51), 0, "short series must not stretch past its last sample")
    }

    func testLineChartFiltersNonFinitePointsAndClampsUltraLongLegendLabels() throws {
        let start = Date(timeIntervalSince1970: 70_000)
        func samplePoints(_ pairs: [(TimeInterval, Double)]) -> [ChartPoint] { pairs.map { ChartPoint(timestamp: start.addingTimeInterval($0.0), value: $0.1) } }
        let view = PlotChartView(kind: .line)
        view.legendLabels = ["opentelemetry.instrumentation.http.server.request.duration.milliseconds.histogram.p99.extremely.long.metric.name", "secondary.metric"]
        view.reading = ChartReading(series: [C.series(samplePoints([(0, 10), (2, 20), (4, .infinity), (6, .nan), (8, 30), (10, 40)]), role: .primary, expectedInterval: 2)])

        let grid = try chartGrid(view, width: 200, height: 90)
        let layout = PlotChartView.legendLayout(labels: view.legendLabels, in: view.bounds)
        XCTAssertEqual(layout.count, 1, "second legend item stops cleanly once width is exhausted")
        XCTAssertTrue(layout[0].textRect.maxX <= view.bounds.maxX - 2 && layout[0].textRect.width > 0)
        XCTAssertGreaterThan(alphaPixels(grid, x: 4..<(grid.width - 4), y: (grid.height / 3)..<(grid.height - 4), threshold: 50), 0,
                             "finite points still plot when non-finite samples are present")

        view.reading = ChartReading(series: [C.series(samplePoints([(0, .nan), (2, .infinity)]), role: .primary, expectedInterval: 2)])
        XCTAssertNotNil(C.renderBitmap(view))

        let wide = PlotChartView(kind: .line)
        wide.reading = ChartReading(series: [
            C.series(samplePoints([(0, -1e308), (2, -1e308)]), role: .primary, expectedInterval: 2),
            C.series(samplePoints([(0, 1e308), (2, 1e308)]), role: .secondary, expectedInterval: 2),
        ])
        let wideGrid = try chartGrid(wide, width: 120, height: 60)
        XCTAssertGreaterThan(alphaPixels(wideGrid, y: 0..<(wideGrid.height / 4), threshold: 50), 0, "top line must stay near top under overflowing span")
        XCTAssertGreaterThan(alphaPixels(wideGrid, y: (wideGrid.height * 3 / 4)..<wideGrid.height, threshold: 50), 0, "bottom line must stay near bottom under overflowing span")
    }

    func testPlotChartsWithholdStaleAndUnavailableSeries() throws {
        let fresh = Freshness.fresh(receivedAt: now), stale = Freshness.stale(lastSeen: now.addingTimeInterval(-600), reason: .intervalMissed)
        let unavailable = Freshness.unavailable(reason: .sourceError("stopped"))
        func makeReading(kind: PlotChartView.Kind, freshness: Freshness) -> ChartReading {
            let first = C.series(points(80_000, count: 20, value: 0.7), role: .primary, freshness: freshness)
            let second = C.series(points(80_000, count: 20, value: 0.25), role: .secondary, freshness: freshness)
            return ChartReading(series: [.sparkline, .bars, .value].contains(kind) ? [first] : [first, second])
        }

        for kind in [PlotChartView.Kind.sparkline, .line, .bars, .stackedBars, .mirroredBars] {
            let view = PlotChartView(kind: kind, frame: NSRect(x: 0, y: 0, width: 240, height: 80))
            view.reading = ChartReading()
            let emptyPNG = try png(view)
            view.reading = makeReading(kind: kind, freshness: fresh)
            XCTAssertNotEqual(try png(view), emptyPNG, "\(kind): fresh series must plot")
            for withheld in [stale, unavailable] {
                view.reading = makeReading(kind: kind, freshness: withheld)
                XCTAssertEqual(try png(view), emptyPNG, "\(kind): \(withheld) must draw the missing state, not stale plots")
            }
        }

        let mirrored = PlotChartView(kind: .mirroredBars)
        mirrored.reading = ChartReading(series: [
            C.series(points(80_000, count: 10, value: 50), format: .bytesPerSecond, role: .secondary, freshness: fresh),
            C.series(points(80_000, count: 10, value: 50), format: .bytesPerSecond, role: .primary, freshness: stale),
        ])
        let grid = try chartGrid(mirrored), midY = grid.height / 2
        XCTAssertGreaterThan(alphaPixels(grid, y: 4..<(midY - 4)), 0, "fresh upper arm draws")
        XCTAssertEqual(alphaPixels(grid, y: (midY + 4)..<(grid.height - 4)), 0, "stale lower arm draws nothing")
    }

    func testRingScalingNoteClampingAndRTLMirroring() throws {
        let ring = RingChartView(), fresh = Freshness.fresh(receivedAt: now)
        let ratioDesc = try MetricDescriptor(
            identity: MetricIdentity(source: "otlp", resource: "gpu", name: "ai.kv.occupancy"),
            instrument: .gauge, unit: .one, shape: .scalar, semantics: .ratio
        )
        let cases: [([Double], MetricFormat, MetricDescriptor?, Double)] = [
            ([0.42], .ratio(fractionDigits: 0), nil, 0.42), ([42], .percent(fractionDigits: 0), nil, 0.42),
            ([52.5], .temperature, nil, 0.5), ([15], .power, nil, 0.25),
            ([25, 200, 50], .number(fractionDigits: 0), nil, 0.25), ([0.65], .number(fractionDigits: 2), ratioDesc, 0.65),
        ]
        for (values, format, desc, expected) in cases {
            let pts = values.enumerated().map { ChartPoint(timestamp: now.addingTimeInterval(Double($0.offset)), value: $0.element) }
            (ring.descriptor, ring.reading) = (desc, ChartReading(series: [C.series(pts, format: format, role: .primary, freshness: fresh, expectedInterval: 1)]))
            XCTAssertEqual(try XCTUnwrap(ring.segments.first?.fraction), expected, accuracy: 0.001)
        }

        for side: CGFloat in [10, 30, 44, 96] {
            let bounds = NSRect(x: 0, y: 0, width: side, height: side), note = RingChartView.noteRect(in: bounds)
            XCTAssertTrue(note.minY >= bounds.minY && note.maxY <= bounds.maxY, "side \(side)")
            if side == 96 { XCTAssertEqual(note.minY, bounds.midY - 27, accuracy: 0.01) }
        }
        let smallRing = RingChartView(frame: NSRect(x: 0, y: 0, width: 36, height: 36))
        smallRing.reasonText = "No data"
        XCTAssertNotNil(C.renderBitmap(smallRing))

        let tinyValue = PlotChartView(kind: .value, frame: .zero)
        tinyValue.reading = reading(values: [0.42], freshness: fresh)
        tinyValue.draw(.zero)

        let valueView = PlotChartView(kind: .value, frame: NSRect(x: 0, y: 0, width: 240, height: 56))
        valueView.reading = reading(values: [0.42], freshness: fresh)
        func topHalfInk(_ direction: NSUserInterfaceLayoutDirection) throws -> (left: Int, right: Int) {
            valueView.userInterfaceLayoutDirection = direction
            let grid = try XCTUnwrap(C.rasterizeRGBA(valueView)), y = 0..<(grid.height / 2)
            return (alphaPixels(grid, x: 0..<(grid.width / 2), y: y, threshold: 40),
                    alphaPixels(grid, x: (grid.width / 2)..<grid.width, y: y, threshold: 40))
        }
        let ltr = try topHalfInk(.leftToRight), rtl = try topHalfInk(.rightToLeft)
        XCTAssertGreaterThan(ltr.left, ltr.right, "LTR value aligns on the left")
        XCTAssertGreaterThan(rtl.right, rtl.left, "RTL value aligns on the right")

        let legendBounds = NSRect(x: 0, y: 0, width: 240, height: 90)
        let rtlLegend = PlotChartView.legendLayout(labels: ["CPU", "GPU"], in: legendBounds, isRTL: true)
        XCTAssertEqual(rtlLegend.count, 2)
        XCTAssertEqual(rtlLegend[0].swatchX + 8, legendBounds.maxX - 2, accuracy: 0.01)
        XCTAssertTrue(rtlLegend[0].swatchX > rtlLegend[0].textRect.maxX && rtlLegend[0].textRect.minX > rtlLegend[1].swatchX + 8 && rtlLegend[1].textRect.minX >= legendBounds.minX + 2)

        let lineView = PlotChartView(kind: .line, frame: legendBounds)
        (lineView.userInterfaceLayoutDirection, lineView.legendLabels) = (.rightToLeft, ["CPU", "GPU"])
        lineView.reading = reading(values: [0.2, 0.5, 0.8], freshness: fresh)
        XCTAssertNotNil(C.renderBitmap(lineView))
    }

    // MARK: - Helpers

    private func points(_ epoch: TimeInterval, count: Int = 60, value: Double, skipping: Range<Int>? = nil) -> [ChartPoint] {
        let start = Date(timeIntervalSince1970: epoch)
        return (0..<count).filter { skipping?.contains($0) != true }.map { ChartPoint(timestamp: start.addingTimeInterval(Double($0) * 2), value: value) }
    }
    private func barColumns(for width: CGFloat) -> Int { max(1, Int((width - DS.Metrics.popupInset * 2) / DS.Metrics.barPitch)) }
    private func chartGrid(_ view: NSView, width: CGFloat = 300, height: CGFloat = 100) throws -> C.PixelGrid {
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        return try XCTUnwrap(C.rasterizeRGBA(view))
    }
    private func png(_ view: NSView) throws -> Data { try XCTUnwrap(C.renderBitmap(view)?.representation(using: .png, properties: [:])) }
    private func alphaPixels(_ grid: C.PixelGrid, x: Range<Int>? = nil, y: Range<Int>? = nil, threshold: Int = 90) -> Int {
        grid.countPixels(x: x ?? 0..<grid.width, y: y ?? 0..<grid.height) { grid.hasAlpha(x: $0, y: $1, threshold: threshold) }
    }
    private func columnInked(_ grid: C.PixelGrid, column: Int, columns: Int, width: CGFloat, y: Range<Int>? = nil) -> Bool {
        let pitch = (width - DS.Metrics.popupInset * 2) / CGFloat(columns)
        let x = Int((DS.Metrics.popupInset + (CGFloat(column) + 0.5) * pitch) * grid.scale)
        return (y ?? 0..<grid.height).contains { grid.hasAlpha(x: x, y: $0) }
    }
    private func reading(values: [Double], freshness: Freshness) -> ChartReading {
        let pts = values.enumerated().map { ChartPoint(timestamp: now.addingTimeInterval(Double($0.offset)), value: $0.element) }
        let display = BuiltinMetrics.cpuUtilization.display
        return ChartReading(series: [C.series(pts, title: display.title, format: display.format, role: display.role, freshness: freshness, expectedInterval: 1)])
    }
    private func inkHalves(up: [ChartPoint], down: [ChartPoint]) throws -> (upper: Int, lower: Int) {
        let view = PlotChartView(kind: .mirroredBars)
        view.reading = ChartReading(series: [C.series(up, role: .primary), C.series(down, role: .secondary)])
        let grid = try chartGrid(view), middle = grid.height / 2
        return (alphaPixels(grid, y: middle..<grid.height), alphaPixels(grid, y: 0..<middle))
    }
    private func redQuadrants(_ grid: C.PixelGrid) -> (topLeft: Int, topRight: Int, bottomLeft: Int, bottomRight: Int) {
        let midX = grid.width / 2, midY = grid.height / 2, margin = 3
        func count(_ xs: Range<Int>, _ ys: Range<Int>) -> Int { grid.countPixels(x: xs, y: ys) { grid.isRed(x: $0, y: $1, minAlpha: 128) } }
        return (count(0..<(midX - margin), 0..<(midY - margin)), count((midX + margin + 1)..<grid.width, 0..<(midY - margin)),
                count(0..<(midX - margin), (midY + margin + 1)..<grid.height), count((midX + margin + 1)..<grid.width, (midY + margin + 1)..<grid.height))
    }
}
