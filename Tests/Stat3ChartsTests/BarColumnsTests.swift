import AppKit
import XCTest
@testable import Stat3Charts
@testable import Stat3Model

final class BarColumnsTests: XCTestCase {
    private let epoch = Date(timeIntervalSince1970: 1_000)

    private func points(_ values: [(TimeInterval, Double)]) -> [ChartPoint] { values.map { ChartPoint(timestamp: epoch.addingTimeInterval($0.0), value: $0.1) } }
    private func series(_ points: [ChartPoint], expectedInterval: TimeInterval? = nil) -> ChartSeries {
        ChartsTestSupport.series(points, source: "test", resource: "test", name: MetricName(rawValue: "test.metric"), title: .literal("Test"),
                                 format: .percent(fractionDigits: 0), freshness: .unavailable(reason: .noData), expectedInterval: expectedInterval)
    }

    func testAnchoringGapsAveragingCadenceAndEmptyCharts() {
        let anchored = BarColumns.make(points: [points([(0, 1), (2, 2), (4, 3)])], columns: 5)
        XCTAssertEqual(anchored.bucket, 2)
        XCTAssertEqual((0..<5).map { anchored.isFilled($0) }, [false, false, true, true, true])
        XCTAssertEqual((2..<5).map { anchored.value(0, at: $0) }, [1, 2, 3])
        XCTAssertEqual(anchored.runs(series: 0), [2..<5])

        let gapped = BarColumns.make(points: [points([(0, 1), (2, 2), (12, 3), (14, 4)])], columns: 8)
        XCTAssertEqual((0..<8).filter { gapped.isFilled($0) }, [0, 1, 6, 7])
        XCTAssertEqual([gapped.value(0, at: 6), gapped.value(0, at: 7)], [3, 4])
        XCTAssertEqual(gapped.runs(series: 0), [0..<2, 6..<8])

        let fast = points((0..<8).map { (TimeInterval($0) * 2, Double($0 + 1)) })
        let averaged = BarColumns.make(points: [fast], columns: 3, cadence: 8)
        XCTAssertTrue(averaged.bucket == 8 && averaged.counts == [[2, 4, 2]] && (0..<3).map { averaged.value(0, at: $0) } == [1.5, 4.5, 7.5])

        let mixed = BarColumns.make(series: [
            series(points([(0, 1), (2, 2), (4, 3), (6, 4)]), expectedInterval: 2),
            series(points([(0, 10), (8, 20)]), expectedInterval: 8),
        ], columns: 2)
        XCTAssertTrue(mixed.bucket == 8 && mixed.value(1, at: 0) == 10 && mixed.value(1, at: 1) == 20 && mixed.value(0, at: 0) != 0)
        XCTAssertEqual(BarColumns.make(series: [series(points([(0, 1), (2, 2), (4, 3), (600, 4), (602, 5)]))], columns: 4).bucket, 2)

        let single = BarColumns.make(points: [points([(0, 7)])], columns: 4)
        XCTAssertTrue(single.bucket == BarColumns.fallbackCadence && !single.isFilled(2) && single.isFilled(3) && single.value(0, at: 3) == 7)
        let empty = BarColumns.make(points: [[], []], columns: 6)
        XCTAssertTrue(empty.counts == [[0, 0, 0, 0, 0, 0], [0, 0, 0, 0, 0, 0]] && empty.peak() == 0)
        XCTAssertEqual(BarColumns.make(points: [], columns: 4).runs(series: 0), [])

        let many = BarColumns.make(points: [points((0..<21).map { (TimeInterval($0) * 2, Double($0)) })], columns: 5)
        XCTAssertTrue((0..<5).filter { many.isFilled($0) }.count == 5 && many.value(0, at: 0) == 16 && many.value(0, at: 4) == 20)
        let peaks = BarColumns.make(points: [points([(0, 90), (2, 3), (40, 4)]), points([(0, 80), (2, 2), (40, 5)])], columns: 12)
        XCTAssertEqual([peaks.peak(), peaks.stackedPeak()], [5, 9])

        // A tick slightly early (3.999 s vs 4.0) snaps to the nearest slot instead of leaving a hole.
        let jittered = BarColumns.make(points: [points([(0, 1), (2.001, 2), (3.999, 3), (6.001, 4)])], columns: 4, cadence: 2)
        XCTAssertTrue((0..<4).filter { jittered.isFilled($0) } == [0, 1, 2, 3] && jittered.value(0, at: 2) == 3)
    }

    func testAsymmetricMultiSeriesTracksPerSeriesGapsWithoutFabricatingZero() {
        let s0 = points([(0, 10), (2, 20), (4, 0), (6, 40), (8, 50), (10, 60)]), s1 = points([(0, 5), (2, 15), (8, 25), (10, 35)])
        let columns = BarColumns.make(points: [s0, s1], columns: 6, cadence: 2)
        XCTAssertEqual(columns.counts, [[1, 1, 1, 1, 1, 1], [1, 1, 0, 0, 1, 1]])
        XCTAssertEqual(columns.value(0, at: 2), 0, "an actual zero reading is preserved")
        XCTAssertTrue(columns.value(1, at: 2) == nil && columns.value(1, at: 3) == nil, "a missing bucket is nil, never 0")
        XCTAssertTrue(columns.isFilled(series: 0, at: 2) && !columns.isFilled(series: 1, at: 2) && columns.isFilled(2) && !columns.isAllFilled(2) && columns.isAllFilled(0) && columns.isAllFilled(5))
        XCTAssertTrue(columns.runs(series: 0) == [0..<6] && columns.runs(series: 1) == [0..<2, 4..<6] && columns.commonRuns() == [0..<2, 4..<6])
        XCTAssertEqual([columns.peak(), columns.stackedPeak()], [60, 95])
    }

    func testStackedPeakSkipsPartiallyFilledColumnsEvenWhenOneSeriesIsHuge() {
        let columns = BarColumns.make(points: [points([(0, 10), (2, 500), (4, 20)]), points([(0, 5), (4, 15)])], columns: 3, cadence: 2)
        XCTAssertTrue(columns.value(1, at: 1) == nil && columns.peak() == 500 && columns.stackedPeak() == 35)
    }

    func testTimelineCapsLongSleepGapAndExtremeNTPJumpToRightmostWindow() {
        let thirtyDays: TimeInterval = 30 * 86_400
        let slept = BarColumns.timeline(points: [points([(0, 10), (thirtyDays - 2, 40), (thirtyDays, 80)])], cadence: 2)
        XCTAssertEqual(slept.columns, BarColumns.maxColumns)
        XCTAssertTrue(slept.value(0, at: slept.columns - 1) == 80 && slept.value(0, at: slept.columns - 2) == 40 && slept.value(0, at: 0) == nil)

        let ntpJump: TimeInterval = 1e12, jumped = BarColumns.timeline(points: [points([(0, 5), (ntpJump, 99)])], cadence: 2)
        XCTAssertTrue(jumped.columns == BarColumns.maxColumns && jumped.value(0, at: jumped.columns - 1) == 99 && jumped.counts[0].reduce(0, +) == 1)
        XCTAssertEqual(BarColumns.fittingColumns(series: [series(points([(0, 5), (ntpJump, 99)]), expectedInterval: 2)], maximum: 90), 90)
    }

    func testTimelinePreservesOldestPointAcrossBucketBoundaryTimestamps() {
        // epoch=1000, bucket=2: 1000.6 -> bucket 500, 1003.4 -> bucket 502; must keep all 3 columns.
        let layout = BarColumns.timeline(points: [points([(0.6, 11), (2.0, 22), (3.4, 33)])], cadence: 2)
        XCTAssertEqual(layout.columns, 3)
        XCTAssertEqual((0..<3).map { layout.value(0, at: $0) }, [11, 22, 33], "oldest point across bucket boundary must not be dropped")
    }

    func testFittingColumnsClampsNonPositiveMaximum() {
        let sample = series(points([(0, 1), (2, 2), (4, 3)]), expectedInterval: 2)
        for (input, maxCols) in [([], 0), ([], -10), ([sample], 0), ([sample], -5)] {
            XCTAssertEqual(BarColumns.fittingColumns(series: input, maximum: maxCols), 1)
        }
    }

    func testNonFiniteSampleValuesAreIgnoredAndDoNotPoisonBucketMeans() {
        let samples = points([
            (0, 10), (0.2, .nan), (0.4, .infinity), (0.6, 20),
            (2, .nan), (2.2, -.infinity),
            (4, 30),
        ])
        let columns = BarColumns.make(points: [samples], columns: 3, cadence: 2)

        XCTAssertEqual(columns.counts, [[2, 0, 1]])
        XCTAssertEqual(columns.value(0, at: 0), 15, "non-finite points must not poison finite bucket means")
        XCTAssertNil(columns.value(0, at: 1), "a bucket with only non-finite points stays empty")
        XCTAssertFalse(columns.isFilled(series: 0, at: 1))
        XCTAssertEqual(columns.value(0, at: 2), 30)
    }

    func testInvalidCadenceFallsBackAndStackedPeakCapsOverflow() {
        let sample = points([(0, 10), (2, 20), (4, 30)])
        for invalid in [Double.nan, .infinity, -.infinity, 0, -2] {
            let made = BarColumns.make(points: [sample], columns: 3, cadence: invalid, fallbackCadence: invalid)
            XCTAssertTrue(made.bucket.isFinite && made.bucket > 0)
            XCTAssertEqual(made.bucket, 2)

            let empty = BarColumns.make(points: [[]], columns: 3, cadence: invalid, fallbackCadence: invalid)
            XCTAssertEqual(empty.bucket, BarColumns.fallbackCadence)

            let timeline = BarColumns.timeline(points: [sample], cadence: invalid)
            XCTAssertTrue(timeline.bucket.isFinite && timeline.bucket > 0)
            XCTAssertEqual(timeline.columns, 3)
        }

        let hugeA = points([(0, .greatestFiniteMagnitude)])
        let hugeB = points([(0, .greatestFiniteMagnitude)])
        let stacked = BarColumns.make(points: [hugeA, hugeB], columns: 2, cadence: 2)
        XCTAssertTrue(stacked.stackedPeak().isFinite)
        XCTAssertEqual(stacked.stackedPeak(), .greatestFiniteMagnitude)

        let sameBucketHuge = BarColumns.make(points: [points([(0, 1e308), (0.2, 1e308)])], columns: 2, cadence: 2)
        XCTAssertEqual(sameBucketHuge.counts, [[0, 2]])
        XCTAssertEqual(sameBucketHuge.value(0, at: 1) ?? 0, 1e308, accuracy: 1e300)
        XCTAssertEqual(BarScale.stacked([hugeA, hugeB], window: 240), .greatestFiniteMagnitude)
    }

    func testMakeIgnoresNonFiniteTimestampsInNewestFallback() {
        let valid = points([(0, 10), (2, 20)])
        for badTimestamp in [TimeInterval.infinity, -.infinity, .nan].map(Date.init(timeIntervalSinceReferenceDate:)) {
            let mixedSeries = BarColumns.make(points: [valid, [ChartPoint(timestamp: badTimestamp, value: 99)]], columns: 4, cadence: 2)
            XCTAssertEqual([mixedSeries.value(0, at: 2), mixedSeries.value(0, at: 3)], [10, 20], "non-finite timestamp in sibling series must not drop valid points")
            let trailingBad = BarColumns.make(points: [valid + [ChartPoint(timestamp: badTimestamp, value: 99)]], columns: 4, cadence: 2)
            XCTAssertEqual([trailingBad.value(0, at: 2), trailingBad.value(0, at: 3)], [10, 20], "trailing non-finite timestamp must not drop finite points")
        }
    }
}

@MainActor
final class BarScaleTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 40_000)

    func testPercentileStackedMirroredAndFixedScales() {
        XCTAssertEqual([BarScale.percentile([Double](repeating: 20, count: 119) + [2_000], 0.9), BarScale.percentile([], 0.9)], [20, 1])
        XCTAssertEqual(BarScale.stacked([series([Double](repeating: 10, count: 59) + [1_000])]), 10)
        let mirrored = BarScale.pair(up: series([Double](repeating: 10, count: 60)), down: series([Double](repeating: 40, count: 60)))
        XCTAssertEqual([mirrored.up, mirrored.down, mirrored.combined], [10, 50, 50])
        XCTAssertEqual([BarScale.fixedScale(for: .ratio(fractionDigits: 0)), BarScale.fixedScale(for: .percent(fractionDigits: 0)), BarScale.fixedScale(for: .bytesPerSecond)], [1, 100, nil])
        for (fraction, expected) in [(-0.5, 10.0), (-.infinity, 10), (.nan, 10), (1.5, 40), (.infinity, 40)] {
            XCTAssertEqual(BarScale.percentile([10, 20, 30, 40], fraction), expected)
        }
    }

    func testAnOverScaleColumnKeepsAGapAndACap() throws {
        // The drawn window ends at the spike, so the scale comes from the typical column, not the peak.
        var values = [Double](repeating: 10, count: 59)
        values.append(1_000)
        let view = PlotChartView(kind: .bars)
        view.frame = NSRect(x: 0, y: 0, width: 300, height: 100)
        view.reading = ChartReading(series: [series(values)])

        let grid = try XCTUnwrap(ChartsTestSupport.rasterizeRGBA(view))
        let contentWidth = view.bounds.width - DS.Metrics.popupInset * 2
        let columns = max(1, Int(contentWidth / DS.Metrics.barPitch))
        let pitch = contentWidth / CGFloat(columns)
        let x = Int((DS.Metrics.popupInset + (CGFloat(columns) - 0.5) * pitch) * grid.scale)

        XCTAssertTrue(grid.hasAlpha(x: x, y: Int(0.5 * grid.scale), threshold: 90), "the cap sits on the top edge")
        XCTAssertFalse(grid.hasAlpha(x: x, y: Int(1.5 * grid.scale), threshold: 50),
                       "a 1pt gap separates the cap from the body")
        XCTAssertTrue(grid.hasAlpha(x: x, y: Int(10 * grid.scale), threshold: 90), "the body is below it")
    }

    func testStackedSkipsOverflowingTimestampsAndNonFiniteValues() {
        let farFuture = [
            ChartPoint(timestamp: Date(timeIntervalSince1970: 1e20), value: 10),
            ChartPoint(timestamp: Date(timeIntervalSince1970: 1e20 + 2), value: 20),
        ]
        XCTAssertEqual(BarScale.stacked([farFuture], window: 1), 1)

        let farPast = [ChartPoint(timestamp: Date(timeIntervalSince1970: -1e20), value: 15)]
        XCTAssertEqual(BarScale.stacked([farPast], window: 1), 1)

        let mixed = [
            ChartPoint(timestamp: start, value: 10),
            ChartPoint(timestamp: start.addingTimeInterval(2), value: .nan),
            ChartPoint(timestamp: start.addingTimeInterval(4), value: .infinity),
            ChartPoint(timestamp: start.addingTimeInterval(6), value: 20),
        ]
        XCTAssertEqual(BarScale.stacked([mixed], window: 20), 20)
    }

    func testPairScalesNonEmptySideDirectlyWhenOtherSideIsEmpty() {
        let liveUp = series([Double](repeating: 100, count: 60)).points
        let liveDown = series([Double](repeating: 200, count: 60)).points
        let cases: [([ChartPoint], [ChartPoint], Double, Double, Double)] = [
            (liveUp, [], 100, 1, 100), ([], liveDown, 1, 200, 200), ([], [], 1, 1, 1),
        ]
        for (up, down, expUp, expDown, expCombined) in cases {
            let result = BarScale.pair(up: up, down: down)
            XCTAssertEqual(result.up, expUp)
            XCTAssertEqual(result.down, expDown)
            XCTAssertEqual(result.combined, expCombined)
        }
    }

    func testPairPreservesUnevenHistoryLengths() {
        var upValues = [Double](repeating: 10, count: 59)
        upValues.append(1_000)
        let upPoints = series(upValues).points
        let downPoints = (55..<60).map { index in
            ChartPoint(timestamp: start.addingTimeInterval(Double(index) * 2), value: 40)
        }

        let scale = BarScale.pair(up: upPoints, down: downPoints)
        XCTAssertEqual(scale.up, 10, "full 60-point history preserves 90th-percentile spike rejection")
        XCTAssertEqual(scale.down, 50)
        XCTAssertEqual(scale.combined, 50)
    }

    func testChartScaleHandlesExtremesSubnormalsAndNonFiniteInputs() {
        XCTAssertEqual(ChartScale.niceCeiling(23), 50)
        XCTAssertEqual(ChartScale.niceCeiling(61), 100)
        XCTAssertEqual(ChartScale.niceCeiling(.greatestFiniteMagnitude), .greatestFiniteMagnitude)
        XCTAssertTrue(ChartScale.niceCeiling(.greatestFiniteMagnitude).isFinite)
        XCTAssertEqual(ChartScale.niceCeiling(.leastNonzeroMagnitude), .leastNonzeroMagnitude)
        XCTAssertGreaterThan(ChartScale.niceCeiling(.leastNonzeroMagnitude), 0)
        for invalid in [Double.nan, .infinity, -.infinity, 0, -5] {
            XCTAssertEqual(ChartScale.niceCeiling(invalid), 1)
        }
    }

    func testBarCapRejectsNonFiniteAndNonPositiveInputs() {
        for (span, value, scale) in [
            (CGFloat(40), Double.nan, 10.0), (40, .infinity, 10), (40, 5, .nan), (40, 5, .infinity), (40, 5, 0),
            (40, 5, -5), (.nan, 5, 10), (.infinity, 5, 10), (0, 5, 10), (-10, 5, 10),
        ] { XCTAssertEqual(BarCap.bodyHeight(span: span, value: value, scale: scale), 0) }
        for (value, scale) in [(Double.nan, 10.0), (10, .nan), (10, .infinity), (10, 0)] {
            XCTAssertFalse(BarCap.isClipped(value: value, scale: scale))
        }
        XCTAssertEqual(BarCap.bodyHeight(span: 40, value: .greatestFiniteMagnitude, scale: 0.0001), 40 - BarCap.inset)
    }

    private func series(_ values: [Double]) -> ChartSeries {
        let points = values.enumerated().map { ChartPoint(timestamp: start.addingTimeInterval(Double($0.offset) * 2), value: $0.element) }
        return ChartsTestSupport.series(points, name: BuiltinMetrics.networkIO.name, format: .bytesPerSecond)
    }
}
