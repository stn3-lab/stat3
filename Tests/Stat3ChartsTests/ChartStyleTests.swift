import AppKit
import XCTest
@testable import Stat3Charts
import Stat3Model

/// The dual instrument language: `fineTicks` and `pixelMatrix` share one 270° dial and one wall-clock
/// column grammar, and differ only in how their marks are drawn.
@MainActor
final class ChartStyleTests: XCTestCase {
    private let now = ChartsTestSupport.referenceDate

    func testTheTwoStylesCarryLocalizedTitles() {
        XCTAssertEqual(ChartStyle.allCases, [.fineTicks, .pixelMatrix])
        XCTAssertEqual(ChartStyle.allCases.map(\.rawValue), ["fineTicks", "pixelMatrix"])
        XCTAssertTrue(ChartStyle.allCases.allSatisfy { !$0.titleKey.rawValue.isEmpty })
        XCTAssertEqual(ChartStyle(rawValue: "pixelMatrix"), .pixelMatrix, "the persisted raw value is stable")
    }

    func testThePixelStyleIsBolderAndSparserThanTheFineStyle() {
        for diameter in [96.0, 72.0, 44.0, 27.0] {
            XCTAssertGreaterThan(ChartStyle.fineTicks.tickCount(diameter: diameter), ChartStyle.pixelMatrix.tickCount(diameter: diameter))
            XCTAssertGreaterThan(ChartStyle.pixelMatrix.tickWidth(diameter: diameter), ChartStyle.fineTicks.tickWidth(diameter: diameter))
        }
        for style in ChartStyle.allCases {
            XCTAssertEqual(style.tickCount(diameter: 14), 0, "a mini ring falls back to the arc")
            XCTAssertGreaterThan(style.tickCount(diameter: 16), 0)
        }
    }

    func testTheTickSweepAndOrientationPointsMatchTheDialLanguage() {
        let ticks = DialTicks(count: 37)
        XCTAssertEqual(ticks.offsets.first ?? 0, 225, accuracy: 0.001)
        XCTAssertEqual(ticks.offsets.last ?? 0, 495, accuracy: 0.001)
        XCTAssertEqual(ChartsTestSupport.position(ticks.offsets.last ?? 0), 135, accuracy: 0.001)
        XCTAssertEqual(ticks.offsets[ticks.count / 2], 360, accuracy: 0.001)
        for offset in ticks.offsets {
            let visual = ChartsTestSupport.position(offset)
            XCTAssertFalse(visual > 135.5 && visual < 224.5, "a tick at \(visual)° would sit in the 6:00 mouth")
        }

        let dial = DialTicks(count: 24), center = NSPoint(x: 50, y: 50), radius: CGFloat = 20
        for index in [0, 6, 12, 23] {
            let theta = dial.offsets[index] * .pi / 180
            let screen = NSPoint(x: center.x + sin(theta) * radius, y: center.y + cos(theta) * radius)
            let unflipped = dial.point(index: index, center: center, radius: radius, isFlipped: false)
            let flipped = dial.point(index: index, center: center, radius: radius, isFlipped: true)
            for (actual, expected) in [(unflipped.x, screen.x), (unflipped.y, screen.y), (flipped.x, screen.x), (flipped.y, center.y - (screen.y - center.y))] {
                XCTAssertEqual(actual, expected, accuracy: 0.01)
            }
        }
    }

    func testAMissingOrStaleReadingLightsNoTick() {
        let ticks = DialTicks(count: 36)
        for (fraction, expected) in [(0.0, nil as Range<Int>?), (0.5, 0..<18), (1.0, 0..<36), (4.0, 0..<36)] {
            XCTAssertEqual(ticks.ranges(fractions: [fraction]).first?.range, expected)
        }
        let ranges = ticks.ranges(fractions: [0.7, 0.7])
        XCTAssertEqual(ranges.map(\.index), [0, 1])
        XCTAssertEqual(ranges.map(\.range), [0..<25, 25..<36], "only the remaining 0.3 is lit")
        XCTAssertLessThanOrEqual(ranges.map(\.range.upperBound).max() ?? 0, 36)

        defer { DS.chartStyle = .fineTicks }
        let stale = ChartsTestSupport.series(
            [ChartPoint(timestamp: now, value: 0.8)],
            title: BuiltinMetrics.cpuUtilization.display.title, format: BuiltinMetrics.cpuUtilization.display.format,
            freshness: .stale(lastSeen: now.addingTimeInterval(-600), reason: .intervalMissed)
        )
        for style in ChartStyle.allCases {
            DS.chartStyle = style
            let view = RingChartView(frame: NSRect(x: 0, y: 0, width: 96, height: 96))
            view.reading = ChartReading(series: [stale])
            XCTAssertNotNil(ChartsTestSupport.renderBitmap(view), "\(style) draws its groove")
        }
    }

    // MARK: - Column fill

    func testPixelMatrixBricksStackInBothHostOrientationsAndSegmentedBarClamps() {
        let flippedUp = BarFill.pixelBlocks(filled: NSRect(x: 10, y: 20, width: 3, height: 40), baseline: 60, direction: .up, isFlipped: true)
        XCTAssertTrue(flippedUp.count > 5 && flippedUp.first?.maxY == 60 && flippedUp.last?.minY == 20)
        for (index, brick) in flippedUp.enumerated() {
            XCTAssertTrue(brick.minX == 10 && brick.width == 3 && brick.height <= BarFill.blockHeight + 0.001)
            if index > 0 {
                let expectedGap = brick.height >= BarFill.blockHeight - 0.001 ? BarFill.blockGap : BarFill.blockGap - 0.001
                XCTAssertGreaterThanOrEqual(flippedUp[index - 1].minY - brick.maxY, max(0, expectedGap) - 0.001)
            }
        }
        XCTAssertEqual(flippedUp[0].minY, 60 - BarFill.blockHeight, accuracy: 0.001)

        let unflippedUp = BarFill.pixelBlocks(filled: NSRect(x: 10, y: 20, width: 4, height: 40), baseline: 20, direction: .up, isFlipped: false)
        XCTAssertTrue(unflippedUp.count > 5 && zip(unflippedUp, unflippedUp.dropFirst()).allSatisfy { $1.minY > $0.maxY })
        XCTAssertEqual(unflippedUp.first?.minY ?? -1, 20, accuracy: 0.001)
        XCTAssertEqual(unflippedUp.last?.maxY ?? -1, 60, accuracy: 0.001)

        let flippedDown = BarFill.pixelBlocks(filled: NSRect(x: 0, y: 20, width: 2, height: 6), baseline: 20, direction: .down, isFlipped: true)
        let unflippedDown = BarFill.pixelBlocks(filled: NSRect(x: 0, y: 14, width: 4, height: 6), baseline: 20, direction: .down, isFlipped: false)
        for (actual, expected) in [(flippedDown.first?.minY, CGFloat(20)), (flippedDown.last?.maxY, 26), (unflippedDown.first?.maxY, 20), (unflippedDown.last?.minY, 14)] {
            XCTAssertEqual(actual ?? -1, expected, accuracy: 0.001)
        }

        let frames = SegmentedBar.tickFrames(in: NSRect(x: 0, y: 0, width: 100, height: 12), count: 10, gap: 1)
        XCTAssertTrue(frames.count == 10 && frames[0].minX == 0 && (frames.last?.maxX ?? 101) <= 100)
        for (total, expected) in [(0.0, 0), (0.5, 5), (3.0, 10)] { XCTAssertEqual(SegmentedBar.litCount(total: total, count: 10), expected) }
        XCTAssertEqual(SegmentedBar.ranges(fractions: [0.5, 0.9], count: 10).map(\.range), [0..<5, 5..<10])
        XCTAssertEqual(SegmentedBar.litCount(total: 1.0, count: Int.max), Int.max)
        XCTAssertEqual(SegmentedBar.ranges(fractions: [0.5, 0.5], count: Int.max).last?.range.upperBound, Int.max)
    }

    // MARK: - Pixel probes

    private func appearance(style: ChartStyle) -> ChartAppearance {
        var appearance = ChartAppearance.default
        appearance.style = style
        return appearance
    }

    private func dialGrid(style: ChartStyle, fraction: Double, flipped: Bool = false) throws -> ChartsTestSupport.PixelGrid {
        let appearance = appearance(style: style)
        let probe = ChartsTestSupport.DrawingProbeView(
            frame: NSRect(x: 0, y: 0, width: 96, height: 96), isFlipped: flipped
        ) { bounds, isFlipped in
            DialDraw.draw(
                center: NSPoint(x: bounds.midX, y: bounds.midY),
                diameter: min(bounds.width, bounds.height),
                fractions: fraction > 0 ? [(fraction: fraction, color: NSColor.systemRed)] : [],
                trackColor: NSColor.systemGray, isFlipped: isFlipped, appearance: appearance
            )
        }
        return try XCTUnwrap(ChartsTestSupport.rasterizeRGBA(probe))
    }

    private func barCenterColumn(appearance: ChartAppearance, flipped: Bool = true) throws -> [Bool] {
        let probe = ChartsTestSupport.DrawingProbeView(
            frame: NSRect(x: 0, y: 0, width: 20, height: 60), isFlipped: flipped
        ) { _, isFlipped in
            let filled = NSRect(x: 4, y: 5, width: 12, height: 50)
            BarFill.draw(
                filled, color: .systemRed, baseline: isFlipped ? filled.maxY : filled.minY,
                direction: .up, isFlipped: isFlipped, appearance: appearance
            )
        }
        let grid = try XCTUnwrap(ChartsTestSupport.rasterizeRGBA(probe))
        let x = Int(10 * grid.scale)
        return (0..<grid.height).map { grid.hasAlpha(x: x, y: $0, threshold: 102) }
    }

    func testHalfDialOrientationAndExplicitAppearanceOverride() throws {
        for style in ChartStyle.allCases {
            let normal = try dialGrid(style: style, fraction: 0.5), flipped = try dialGrid(style: style, fraction: 0.5, flipped: true)
            let half = normal.width / 2, upperY = 2..<(Int(CGFloat(normal.height) * 0.40) + 1)
            let leftUpper = normal.countPixels(x: 0..<(half + 1), y: upperY) { normal.isRed(x: $0, y: $1, minAlpha: 102, maxGreenRatio: 0.45) }
            let rightUpper = normal.countPixels(x: (half + 1)..<normal.width, y: upperY) { normal.isRed(x: $0, y: $1, minAlpha: 102, maxGreenRatio: 0.45) }
            XCTAssertTrue(leftUpper > 20 && rightUpper < leftUpper / 2, "\(style): lit sweep is upper-left")
            XCTAssertEqual(normal.countPixels(x: (half - 4)..<(half + 5), y: Int(CGFloat(normal.height) * 0.90)..<(normal.height - 1)) { normal.hasAlpha(x: $0, y: $1, threshold: 38) }, 0)
            let differing = normal.countPixels(x: 0..<normal.width, y: 0..<normal.height) {
                normal.hasAlpha(x: $0, y: $1, threshold: 102) != flipped.hasAlpha(x: $0, y: $1, threshold: 102)
            }
            XCTAssertTrue(normal.width == flipped.width && differing == 0, "\(style): both orientations paint the same dial")
        }

        let original = DS.chartStyle
        defer { DS.chartStyle = original }
        DS.chartStyle = .fineTicks
        XCTAssertNotEqual(try dialGrid(style: .fineTicks, fraction: 0.6).bytes, try dialGrid(style: .pixelMatrix, fraction: 0.6).bytes)
        for flipped in [true, false] {
            let fine = try barCenterColumn(appearance: appearance(style: .fineTicks), flipped: flipped)
            let pixel = try barCenterColumn(appearance: appearance(style: .pixelMatrix), flipped: flipped)
            XCTAssertTrue(pixel.filter { $0 }.count > 10 && innerGaps(in: pixel) > innerGaps(in: fine) && innerGaps(in: pixel) > 3)
        }
        XCTAssertEqual(DS.chartStyle, .fineTicks)
    }

    private func innerGaps(in column: [Bool]) -> Int { column.dropFirst().dropLast().filter { !$0 }.count }

    private func assertNoInk(
        size: CGFloat = 40, flipped: Bool = false, _ message: String = "",
        file: StaticString = #filePath, line: UInt = #line,
        _ draw: @escaping @MainActor (NSRect, Bool) -> Void
    ) throws {
        let probe = ChartsTestSupport.DrawingProbeView(
            frame: NSRect(x: 0, y: 0, width: size, height: size), isFlipped: flipped, draw: draw
        )
        let grid = try XCTUnwrap(ChartsTestSupport.rasterizeRGBA(probe), file: file, line: line)
        let painted = grid.countPixels(x: 0..<grid.width, y: 0..<grid.height) {
            grid.hasAlpha(x: $0, y: $1, threshold: 10)
        }
        XCTAssertEqual(painted, 0, message, file: file, line: line)
    }

    func testBarPlotDrawRunPointsPreservesGapsAndAnchors() throws {
        let points = [(-10.0, 20.0), (-8, 40), (-2, 60), (0, 80)].map {
            ChartPoint(timestamp: now.addingTimeInterval($0.0), value: $0.1)
        }
        let layout = BarColumns.make(points: [points], columns: 6, cadence: 2)
        let rect = NSRect(x: 0, y: 0, width: 60, height: 20)

        for (anchor, firstX, lastX) in [(BarPlotDraw.ColumnAnchor.center, 5.0, 55.0), (.edge, 0.0, 60.0)] {
            let runs = BarPlotDraw.runPoints(layout: layout, series: 0, in: rect, anchor: anchor) {
                rect.minY + rect.height * CGFloat($0 / 100)
            }
            XCTAssertEqual(runs.map(\.count), [2, 2], "two contiguous clusters separated by a gap produce two runs")
            XCTAssertEqual(runs[0][0].x, firstX, accuracy: 0.01)
            XCTAssertEqual(runs[1][1].x, lastX, accuracy: 0.01)
        }

        let contiguous = (0..<5).map { ChartPoint(timestamp: now.addingTimeInterval(Double($0) * 2), value: Double($0 + 1) * 10) }
        let full = BarColumns.make(points: [contiguous], columns: 5, cadence: 2)
        let split = BarPlotDraw.runPoints(layout: full, series: 0, in: rect) { $0 == 30 ? nil : CGFloat($0) }
        XCTAssertEqual(split.map(\.count), [2, 2])
    }

    func testCoreBarLayoutFitsHighCoreCountsWithoutOverflow() throws {
        let content = NSRect(x: 16, y: 8, width: 240, height: DS.Metrics.coreBarHeight)
        for coreCount in [8, 12, 16, 24, 32, 64, 128] {
            let efficiencyCount = coreCount / 4
            let clusters: [CoreCluster?] = (0..<coreCount).map { $0 < efficiencyCount ? .efficiency : .performance }
            let bars = CoreBarLayout.bars(in: content, clusters: clusters)
            XCTAssertEqual(bars.count, coreCount)

            let first = try XCTUnwrap(bars.first)
            let last = try XCTUnwrap(bars.last)
            XCTAssertGreaterThanOrEqual(first.bar.minX, content.minX, "\(coreCount) cores start inside content")
            XCTAssertLessThanOrEqual(last.bar.maxX, content.maxX, "\(coreCount) cores stay strictly inside content")
            XCTAssertTrue(bars.allSatisfy { $0.bar.width > 0 }, "\(coreCount) cores keep positive bar widths")

            for pair in zip(bars, bars.dropFirst()) {
                XCTAssertLessThan(pair.0.bar.maxX, pair.1.bar.minX, "\(coreCount) cores keep positive inter-bar gap")
            }

            let eMaxX = bars[efficiencyCount - 1].bar.maxX
            let pMinX = bars[efficiencyCount].bar.minX
            let regularGap = bars[1].bar.minX - bars[0].bar.maxX
            XCTAssertGreaterThan(pMinX - eMaxX, regularGap, "\(coreCount) cores preserve a wider cluster channel")
            if coreCount <= 24 {
                XCTAssertEqual(pMinX - eMaxX, DS.Metrics.coreClusterGap, accuracy: 0.01)
                XCTAssertEqual(regularGap, DS.Metrics.coreBarGap, accuracy: 0.01)
            }
        }
    }

    func testBarFillPixelBlocksGuardsNonFiniteAndHugeDimensions() {
        let pitch = BarFill.blockHeight + BarFill.blockGap, overCap = CGFloat(BarFill.maxPixelBlocks + 1) * pitch
        for (width, height, baseline) in [
            (4.0, CGFloat.infinity, 0.0), (.infinity, 20, 0), (4, .nan, 0), (4, 20, .infinity),
            (4, .greatestFiniteMagnitude, 0), (4, 1e6, 1e6), (4, 1e9, 1e9), (4, overCap, overCap),
        ] {
            XCTAssertEqual(BarFill.pixelBlocks(filled: NSRect(x: 0, y: 0, width: width, height: height), baseline: baseline, isFlipped: true), [])
        }
        let maxHeight = CGFloat(BarFill.maxPixelBlocks) * pitch
        XCTAssertEqual(
            BarFill.pixelBlocks(filled: NSRect(x: 0, y: 0, width: 4, height: maxHeight), baseline: maxHeight, isFlipped: true).count,
            BarFill.maxPixelBlocks
        )
    }

    func testCoreBarLayoutTerminatesCleanlyInTinyAndDegenerateWidths() {
        let clusters: [CoreCluster?] = (0..<128).map { $0 < 32 ? .efficiency : .performance }
        for (x, width) in [(16.0, 1e-12), (16, 1e-6), (16, 0.01), (16, 1), (1e10, 1e-3), (0, .infinity), (0, .nan)] as [(CGFloat, CGFloat)] {
            let rect = NSRect(x: x, y: 8, width: width, height: DS.Metrics.coreBarHeight)
            let bars = CoreBarLayout.bars(in: rect, clusters: clusters)
            if let first = bars.first, let last = bars.last {
                XCTAssertGreaterThanOrEqual(first.bar.minX, rect.minX)
                XCTAssertLessThanOrEqual(last.bar.maxX, rect.maxX)
                XCTAssertTrue(bars.allSatisfy { $0.bar.width > 0 && $0.bar.width.isFinite })
            }
        }
    }

    func testDrawNormalizedLineHandlesOverflowingRangeSpan() throws {
        let extremeRange = -1e308...1e308
        let validCases: [(Double, ClosedRange<Double>, Double)] = [
            (-1e308, extremeRange, 0), (0, extremeRange, 0.5), (1e308, extremeRange, 1),
            (0, -Double.greatestFiniteMagnitude...Double.greatestFiniteMagnitude, 0.5),
            (5, 5...5, 0.5), (-5, 0...10, 0), (15, 0...10, 1),
        ]
        for (value, range, expected) in validCases {
            XCTAssertEqual(try XCTUnwrap(BarPlotDraw.normalizedFraction(for: value, in: range)), expected, accuracy: 1e-12)
        }
        XCTAssertNil(BarPlotDraw.normalizedFraction(for: .nan, in: 0...10))
        XCTAssertNil(BarPlotDraw.normalizedFraction(for: 5, in: -.infinity...10))

        let points = [(-4.0, -1e308), (-2.0, 0.0), (0.0, 1e308)].map {
            ChartPoint(timestamp: now.addingTimeInterval($0.0), value: $0.1)
        }
        let layout = BarColumns.make(points: [points], columns: 3, cadence: 2)
        let probe = ChartsTestSupport.DrawingProbeView(frame: NSRect(x: 0, y: 0, width: 60, height: 40), isFlipped: false) { bounds, _ in
            BarPlotDraw.drawNormalizedLine(layout: layout, series: 0, in: bounds.insetBy(dx: 2, dy: 2), color: .systemRed, lineWidth: 2)
        }
        let grid = try XCTUnwrap(ChartsTestSupport.rasterizeRGBA(probe))
        let redPixels = grid.countPixels(x: 0..<grid.width, y: 0..<grid.height) {
            grid.isRed(x: $0, y: $1, minAlpha: 80, maxGreenRatio: 0.45)
        }
        XCTAssertGreaterThan(redPixels, 20, "overflowing span must fall back to half-scaled normalization and draw the line")
    }

    func testDrawStackedAndStackedAreaRejectNonFiniteScalesAndRatios() throws {
        let points = (0..<4).map { ChartPoint(timestamp: now.addingTimeInterval(Double($0) * 2), value: 50) }
        let layout = BarColumns.make(points: [points], columns: 4, cadence: 2)

        for badScale in [Double.nan, .infinity, -.infinity, 0, -5] {
            try assertNoInk(flipped: true, "drawStacked must draw nothing for invalid scale \(badScale)") { bounds, _ in
                BarPlotDraw.drawStacked(layout: layout, series: [(0, .systemRed)], scale: badScale, in: bounds)
            }
        }
        for badRatio in [CGFloat.nan, .infinity, -.infinity, -0.5] {
            try assertNoInk("drawStackedArea must ignore non-finite or negative ratio \(badRatio)") { bounds, _ in
                BarPlotDraw.drawStackedArea(layout: layout, in: bounds, layers: [(.systemRed, { _ in badRatio })])
            }
        }
    }

    func testDialDrawSegmentRectsAndSegmentedBarGuardDegenerateGeometry() throws {
        for (center, diameter) in [
            (NSPoint(x: 20, y: 20), CGFloat.nan), (NSPoint(x: 20, y: 20), .infinity),
            (NSPoint(x: 20, y: 20), 0), (NSPoint(x: 20, y: 20), -10),
            (NSPoint(x: CGFloat.nan, y: 20), 30), (NSPoint(x: 20, y: CGFloat.infinity), 30),
        ] as [(NSPoint, CGFloat)] {
            if !(diameter.isFinite && diameter > 0) { XCTAssertEqual(DialDraw.innerRadius(diameter: diameter, style: .fineTicks), 0) }
            try assertNoInk { _, isFlipped in
                DialDraw.draw(center: center, diameter: diameter, fractions: [(0.5, .systemRed)], trackColor: .systemGray, isFlipped: isFlipped)
            }
        }

        for (x, width, height) in [
            (0.0, 0.0, 20.0), (0, 10, -5), (0, .nan, 20), (0, 10, .infinity), (.nan, 10, 20),
        ] as [(CGFloat, CGFloat, CGFloat)] {
            let rect = NSRect(x: x, y: 0, width: width, height: height)
            for style in ChartStyle.allCases { XCTAssertEqual(CoreBarLayout.segmentRects(in: rect, style: style), []) }
        }

        let crowded = SegmentedBar.tickFrames(in: NSRect(x: 0, y: 0, width: 10, height: 12), count: 10, gap: 100)
        XCTAssertEqual(crowded.count, 10)
        XCTAssertTrue(crowded.allSatisfy { $0.width >= 0 && $0.width.isFinite })
        for (width, gap) in [(CGFloat.nan, CGFloat(1)), (100, .infinity)] {
            XCTAssertEqual(SegmentedBar.tickFrames(in: NSRect(x: 0, y: 0, width: width, height: 12), count: 5, gap: gap), [])
        }
    }

    func testBarColumnsExplicitEndAnchorsRightEdgeAndLeavesTrailingGap() {
        let points = [
            ChartPoint(timestamp: now, value: 10),
            ChartPoint(timestamp: now.addingTimeInterval(2), value: 20),
            ChartPoint(timestamp: now.addingTimeInterval(4), value: 30),
        ]
        let defaultAnchored = BarColumns.make(points: [points], columns: 6, cadence: 2)
        XCTAssertEqual((0..<6).map { defaultAnchored.value(0, at: $0) }, [nil, nil, nil, 10, 20, 30])

        let explicitEnd = BarColumns.make(points: [points], columns: 6, cadence: 2, end: now.addingTimeInterval(8))
        XCTAssertEqual((0..<6).map { explicitEnd.value(0, at: $0) }, [nil, 10, 20, 30, nil, nil],
                       "an explicit end date anchors the rightmost column and leaves trailing silence empty")

        let nonFiniteEnd = BarColumns.make(points: [points], columns: 6, cadence: 2,
                                           end: Date(timeIntervalSinceReferenceDate: .nan))
        XCTAssertEqual(nonFiniteEnd, defaultAnchored, "non-finite end falls back to the newest sample")
    }
}
