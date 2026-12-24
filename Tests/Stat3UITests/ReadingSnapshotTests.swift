import XCTest
@testable import Stat3UI
import Stat3Charts
import Stat3Model

@MainActor
final class ReadingSnapshotTests: XCTestCase {
    private let now = UITestSupport.referenceDate

    func testAttributeFilterSelectsOneSeries() {
        let snapshot = UITestSupport.snapshot([series(name: BuiltinMetrics.diskIO.name, attributes: ["direction": "read"], values: [1, 2]),
                                               series(name: BuiltinMetrics.diskIO.name, attributes: ["direction": "write"], values: [3, 4])])
        let reading = snapshot.reading(for: .local(BuiltinMetrics.diskIO.name, attributes: ["direction": "read"]))
        XCTAssertTrue(reading.series.count == 1 && reading.primary?.key.attributes["direction"] == "read" && reading.primaryValue == 2)
    }

    func testUnfilteredReferenceKeepsBothSeries() {
        let snapshot = UITestSupport.snapshot([series(name: BuiltinMetrics.networkIO.name, attributes: ["direction": "receive"], values: [1]),
                                               series(name: BuiltinMetrics.networkIO.name, attributes: ["direction": "transmit"], values: [2])])
        XCTAssertEqual(snapshot.reading(for: .local(BuiltinMetrics.networkIO.name)).series.count, 2)
    }

    func testAnUnqualifiedReferencePrefersThePlainSeriesWhenOneExists() {
        let snapshot = UITestSupport.snapshot([series(name: BuiltinMetrics.fanSpeed.name, values: [1_200]),
                                               series(name: BuiltinMetrics.fanSpeed.name, attributes: ["fan": "0"], values: [1_200]),
                                               series(name: BuiltinMetrics.fanSpeed.name, attributes: ["fan": "1"], values: [1_800])])
        let unqualified = snapshot.reading(for: .local(BuiltinMetrics.fanSpeed.name))
        XCTAssertTrue(unqualified.series.count == 1 && unqualified.primary?.key.attributes.isEmpty == true
                      && snapshot.reading(for: .local(BuiltinMetrics.fanSpeed.name, attributes: ["fan": "1"])).primaryValue == 1_800 && snapshot.fanIndices == [0, 1])
    }

    func testAggregationCombinesSeriesByTimestamp() {
        let snapshot = UITestSupport.snapshot([series(name: BuiltinMetrics.cpuUtilization.name, attributes: ["cpu": "0"], values: [0.2, 0.4]),
                                               series(name: BuiltinMetrics.cpuUtilization.name, attributes: ["cpu": "1"], values: [0.4, 0.8])])
        let reading = snapshot.reading(for: .local(BuiltinMetrics.cpuUtilization.name, aggregation: .average)), averaged = reading.series[0].points.map(\.value)
        XCTAssertTrue(reading.series.count == 1 && averaged.count == 2)
        XCTAssertEqual(averaged[0], 0.3, accuracy: 0.000_001)
        XCTAssertEqual(averaged[1], 0.6, accuracy: 0.000_001)
        XCTAssertEqual(snapshot.reading(for: .local(BuiltinMetrics.cpuUtilization.name, aggregation: .maximum)).series[0].points.map(\.value), [0.4, 0.8])
    }

    func testCombinePreservesUnavailableStaleAndHandlesNonFiniteAndOverflow() throws {
        let name = BuiltinMetrics.cpuUtilization.name
        let unavailA = UITestSupport.series(name: name, values: [0.2], attributes: ["cpu": "0"], at: now, freshness: .unavailable(reason: .permissionDenied))
        let unavailB = UITestSupport.series(name: name, values: [0.4], attributes: ["cpu": "1"], at: now, freshness: .unavailable(reason: .sourceError("x")))
        let combinedUnavail = try XCTUnwrap(UITestSupport.snapshot([unavailA, unavailB], at: now).reading(for: .local(name, aggregation: .average)).primary)
        XCTAssertFalse(combinedUnavail.isAvailable)
        XCTAssertEqual(combinedUnavail.freshness, .unavailable(reason: .permissionDenied))

        let staleReason = Freshness.stale(lastSeen: now, reason: .sourceStopped)
        let staleA = UITestSupport.series(name: name, values: [0.2], attributes: ["cpu": "0"], at: now, freshness: staleReason)
        let staleB = UITestSupport.series(name: name, values: [0.4], attributes: ["cpu": "1"], at: now, freshness: staleReason)
        let combinedStale = try XCTUnwrap(UITestSupport.snapshot([staleA, staleB], at: now).reading(for: .local(name, aggregation: .sum)).primary)
        XCTAssertFalse(combinedStale.isAvailable)
        XCTAssertEqual(combinedStale.freshness, staleReason)

        let hugeA = series(name: name, attributes: ["cpu": "0"], values: [.greatestFiniteMagnitude, 10])
        let hugeB = series(name: name, attributes: ["cpu": "1"], values: [.greatestFiniteMagnitude, 20])
        let hugeSnap = UITestSupport.snapshot([hugeA, hugeB], at: now)
        let avgHuge = try XCTUnwrap(hugeSnap.reading(for: .local(name, aggregation: .average)).primary)
        XCTAssertEqual(avgHuge.points.map(\.value), [.greatestFiniteMagnitude, 15])
        let sumHuge = try XCTUnwrap(hugeSnap.reading(for: .local(name, aggregation: .sum)).primary)
        XCTAssertEqual(sumHuge.points.map(\.value), [30], "overflowing sum bucket must be dropped instead of emitting infinity")

        let dirtyA = series(name: name, attributes: ["cpu": "0"], values: [.nan, 10])
        let dirtyB = series(name: name, attributes: ["cpu": "1"], values: [.infinity, 20])
        let clean = try XCTUnwrap(UITestSupport.snapshot([dirtyA, dirtyB], at: now).reading(for: .local(name, aggregation: .average)).primary)
        XCTAssertEqual(clean.points.map(\.value), [15])

        let normalView = NSView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        for badScale: CGFloat in [.nan, .infinity, -.infinity, 1e30, 0, -2] {
            XCTAssertNil(normalView.cachedBitmap(scale: badScale))
        }
        XCTAssertNil(NSView(frame: NSRect(x: 0, y: 0, width: 20_000, height: 10)).cachedBitmap(scale: 1))
    }

    func testWrongSourceOrResourceMatchesNothing() {
        let snapshot = UITestSupport.snapshot([series(name: BuiltinMetrics.cpuUtilization.name, values: [0.5])])

        XCTAssertTrue(snapshot.reading(for: MetricRef(source: "otlp", resource: .thisHost, name: BuiltinMetrics.cpuUtilization.name)).isEmpty)
        XCTAssertTrue(snapshot.reading(for: MetricRef(source: "local", resource: .id("another-host"), name: BuiltinMetrics.cpuUtilization.name)).isEmpty)
    }

    func testDisplayDefaultsFollowTheUnit() throws {
        for (name, unit, semantics, expected): (MetricName, MetricUnit, MetricSemantics, MetricFormat) in [
            ("custom.bytes", .bytes, .memory, .bytes),
            ("custom.percent", .percent, .utilization, .percent(fractionDigits: 0)),
            ("custom.utilization", .one, .utilization, .ratio(fractionDigits: 0)),
            ("custom.count", .one, .count, .number(fractionDigits: 2)),
        ] {
            XCTAssertEqual(DisplayDefaults.display(for: try descriptor(name: name, unit: unit, semantics: semantics)).format, expected)
        }
    }

    func testEveryFreshnessCaseHasALocalizedReason() {
        let localization = L10n(language: .english)
        XCTAssertNil(localization.text(for: .fresh(receivedAt: now)))
        XCTAssertEqual(localization.text(for: .stale(lastSeen: now, reason: .intervalMissed)), "Stale data")
        XCTAssertEqual(localization.text(for: .unavailable(reason: .permissionDenied)), "Permission required")
    }

    func testAnAgedReadingReportsItsAge() {
        let english = L10n(language: .english), chinese = L10n(language: .simplifiedChinese)
        for (offset, expected) in [(-12.0, "12s ago"), (-240.0, "4m ago"), (-7_200.0, "2h ago"), (600.0, "0s ago")] {
            XCTAssertEqual(english.text(for: .aged(lastSeen: now.addingTimeInterval(offset)), now: now), expected)
        }
        // The catalog test owns the Chinese wording; here only that the key resolves in that table.
        XCTAssertNotEqual(chinese.text(for: .aged(lastSeen: now.addingTimeInterval(-240)), now: now), "4m ago")
        for nonFinite in [TimeInterval.nan, .infinity, -.infinity] {
            XCTAssertEqual(english.text(for: .aged(lastSeen: Date(timeIntervalSinceReferenceDate: nonFinite)), now: now), MetricFormatter.missing)
        }
        let extreme = english.text(for: .aged(lastSeen: Date(timeIntervalSinceReferenceDate: -1e30)), now: now)
        XCTAssertNotNil(extreme)
        XCTAssertNotEqual(extreme, MetricFormatter.missing)
    }

    func testAnAgedSeriesStillDraws() throws {
        let aged = UITestSupport.customSeries(
            name: "custom.push", points: [ChartPoint(timestamp: now, value: 42)], title: "Push",
            at: now, freshness: Freshness.evaluate(lastSeen: now.addingTimeInterval(-600), cadence: .unknown, now: now),
            expectedInterval: nil
        )
        XCTAssertFalse(aged.freshness.isFresh)
        XCTAssertTrue(aged.isAvailable, "an undated reading is shown with its age, not hidden")
        XCTAssertEqual(aged.latest?.value, 42)
    }

    func testReadingRingCircularBufferWrapAroundEvictionAndOutOfOrderUpdates() {
        var ring = ReadingRing(capacity: 4)
        for i in 0..<10 { ring.append(ChartPoint(timestamp: now.addingTimeInterval(Double(i)), value: Double(i))) }
        XCTAssertTrue(ring.count == 4 && ring.points.map(\.value) == [6, 7, 8, 9] && Array(ring).map(\.value) == [6, 7, 8, 9] && ring.latest?.value == 9)

        for (t, v) in [(9.0, 99.0), (7.0, 77.0), (6.0, 66.0)] { ring.append(ChartPoint(timestamp: now.addingTimeInterval(t), value: v)) }
        XCTAssertTrue(ring.points.map(\.value) == [66, 77, 8, 99] && ring.latest?.value == 99)

        var dropRing = ring
        dropRing.append(ChartPoint(timestamp: now.addingTimeInterval(1), value: 1))
        XCTAssertEqual(dropRing.points.map(\.value), [66, 77, 8, 99])

        ring.append(ChartPoint(timestamp: now.addingTimeInterval(7.5), value: 75))
        XCTAssertTrue(ring.points.map(\.value) == [77, 75, 8, 99] && Array(ring).map(\.value) == [77, 75, 8, 99])
    }

    func testFullReadingRingBackwardJumpAtLoZeroRecoversOnNextForwardTickAtLoGreaterThanZero() {
        func point(_ offset: TimeInterval, _ value: Double) -> ChartPoint { ChartPoint(timestamp: now.addingTimeInterval(offset), value: value) }
        var full = ReadingRing(capacity: 3)
        for (offset, value) in [(90.0, 0.0), (100.0, 1.0), (105.0, 2.0), (110.0, 3.0)] { full.append(point(offset, value)) }
        XCTAssertEqual(full.points, [point(100, 1), point(105, 2), point(110, 3)])

        full.append(point(99, 10))
        XCTAssertTrue(full.points == [point(100, 1), point(105, 2), point(110, 3)] && full.latest == point(110, 3))
        full.append(point(101, 11))
        XCTAssertTrue(full.points == [point(99, 10), point(101, 11)] && full.latest == point(101, 11))
        full.append(point(102, 12))
        XCTAssertTrue(full.points == [point(99, 10), point(101, 11), point(102, 12)] && full.latest == point(102, 12))

        var nonFull = ReadingRing(capacity: 6)
        for (offset, value) in [(100.0, 1.0), (105.0, 2.0), (50.0, 10.0)] { nonFull.append(point(offset, value)) }
        XCTAssertEqual(nonFull.latest, point(105, 2))
        nonFull.append(point(51, 11))
        XCTAssertTrue(nonFull.points == [point(50, 10), point(51, 11)] && nonFull.latest == point(51, 11))
    }

    func testIndexedSnapshotLookupMatchesCanonicalLinearSemanticsAcrossManyExternalSeries() throws {
        var allSeries: [ChartSeries] = [
            series(name: BuiltinMetrics.cpuUtilization.name, values: [0.25]),
            series(name: BuiltinMetrics.fanSpeed.name, values: [1_200]),
            series(name: BuiltinMetrics.fanSpeed.name, attributes: ["fan": "0"], values: [1_200]),
            series(name: BuiltinMetrics.fanSpeed.name, attributes: ["fan": "1"], values: [1_800]),
        ]
        var unavailable: [MetricIdentity: UnavailableReason] = [
            MetricIdentity(source: "local", resource: "local", name: BuiltinMetrics.gpuTemperature.name): .unsupported,
            MetricIdentity(source: "otlp", resource: "host-05", name: "ai.queue.depth"): .sourceError("timeout"),
            MetricIdentity(source: "otlp", resource: "host-02", name: "ai.queue.depth"): .permissionDenied,
            MetricIdentity(source: "otlp", resource: "host-09", name: "ai.queue.depth"): .noData,
        ]
        for hostIndex in stride(from: 24, through: 0, by: -1) {
            let resource = ResourceID(rawValue: String(format: "host-%02d", hostIndex))
            for shard in ["b", "a"] {
                let key = SeriesKey(
                    metric: MetricIdentity(source: "otlp", resource: resource, name: "ai.tokens.rate"),
                    attributes: ["shard": shard, "tier": hostIndex % 2 == 0 ? "fast" : "slow"]
                )
                let point = ChartPoint(timestamp: now, value: Double(hostIndex * 10 + (shard == "a" ? 1 : 2)))
                allSeries.append(ChartSeries(
                    key: key,
                    display: MetricDisplay(title: .literal("Tokens"), format: .number(fractionDigits: 0), role: .primary),
                    points: [point], latest: point, freshness: .fresh(receivedAt: now), expectedInterval: 1
                ))
            }
            if hostIndex == 3 {
                let plainKey = SeriesKey(metric: MetricIdentity(source: "otlp", resource: resource, name: "ai.tokens.rate"))
                let point = ChartPoint(timestamp: now, value: 999)
                allSeries.append(ChartSeries(
                    key: plainKey,
                    display: MetricDisplay(title: .literal("Tokens"), format: .number(fractionDigits: 0), role: .primary),
                    points: [point], latest: point, freshness: .fresh(receivedAt: now), expectedInterval: 1
                ))
            }
        }
        allSeries.sort { SeriesKey.canonicalOrder($0.key, $1.key) }

        var snapshot = AppSnapshot(series: allSeries, unavailable: unavailable, hostResource: "local", generatedAt: now)
        let refs: [MetricRef] = [
            .local(BuiltinMetrics.cpuUtilization.name),
            .local(BuiltinMetrics.fanSpeed.name),
            .local(BuiltinMetrics.fanSpeed.name, attributes: ["fan": "1"]),
            MetricRef(source: "otlp", resource: .all, name: "ai.tokens.rate"),
            MetricRef(source: "otlp", resource: .all, name: "ai.tokens.rate", attributes: ["shard": "a"]),
            MetricRef(source: "otlp", resource: .all, name: "ai.tokens.rate", attributes: ["shard": "a", "tier": "fast"]),
            MetricRef(source: "otlp", resource: .id("host-03"), name: "ai.tokens.rate"),
            MetricRef(source: "otlp", resource: .id("host-03"), name: "ai.tokens.rate", attributes: ["shard": "b"]),
            MetricRef(source: "otlp", resource: .id("host-04"), name: "ai.tokens.rate"),
            MetricRef(source: "otlp", resource: .thisHost, name: "ai.tokens.rate"),
            MetricRef(source: "otlp", resource: .id("host-99"), name: "ai.tokens.rate"),
        ]
        for ref in refs {
            let expected = AppSnapshot.matching(snapshot.series, for: ref, hostResource: snapshot.hostResource, key: \.key)
            XCTAssertEqual(snapshot.matchingSeries(for: ref), expected, "indexed lookup diverged for \(ref)")
        }

        // Canonical ordering preserved across `.all` with attribute filter.
        let shardAMatches = snapshot.matchingSeries(for: MetricRef(source: "otlp", resource: .all, name: "ai.tokens.rate", attributes: ["shard": "a"]))
        XCTAssertEqual(shardAMatches.count, 25)
        XCTAssertEqual(shardAMatches.first?.key.metric.resource, "host-00")
        XCTAssertEqual(shardAMatches.last?.key.metric.resource, "host-24")

        // O(1) unavailableReason matches `.thisHost`, `.id`, and lexicographically smallest `.all`.
        XCTAssertEqual(snapshot.unavailableReason(for: .local(BuiltinMetrics.gpuTemperature.name)), .unsupported)
        XCTAssertEqual(snapshot.unavailableReason(for: MetricRef(source: "otlp", resource: .id("host-05"), name: "ai.queue.depth")), .sourceError("timeout"))
        XCTAssertEqual(snapshot.unavailableReason(for: MetricRef(source: "otlp", resource: .all, name: "ai.queue.depth")), .permissionDenied)
        XCTAssertNil(snapshot.unavailableReason(for: MetricRef(source: "otlp", resource: .thisHost, name: "ai.queue.depth")))

        let noHost = AppSnapshot(series: allSeries, unavailable: unavailable, hostResource: nil, generatedAt: now)
        XCTAssertTrue(noHost.matchingSeries(for: .local(BuiltinMetrics.cpuUtilization.name)).isEmpty)
        XCTAssertNil(noHost.unavailableReason(for: .local(BuiltinMetrics.gpuTemperature.name)))

        // Mutating `series` / `unavailable` updates derived indexes and preserves value equality.
        let withCadence = snapshot.withCachedCadences([allSeries[0].key: .observed(2)])
        XCTAssertEqual(withCadence, snapshot)
        unavailable[MetricIdentity(source: "otlp", resource: "host-00", name: "ai.queue.depth")] = .notMonitored
        snapshot.unavailable = unavailable
        XCTAssertEqual(snapshot.unavailableReason(for: MetricRef(source: "otlp", resource: .all, name: "ai.queue.depth")), .notMonitored)
        snapshot.series = [series(name: BuiltinMetrics.memoryUtilization.name, values: [0.6])]
        XCTAssertTrue(snapshot.matchingSeries(for: .local(BuiltinMetrics.cpuUtilization.name)).isEmpty)
        XCTAssertEqual(snapshot.reading(for: .local(BuiltinMetrics.memoryUtilization.name)).primaryValue, 0.6)
    }

    private func series(name: MetricName, attributes: MetricAttributes = [:], values: [Double]) -> ChartSeries {
        UITestSupport.series(name: name, values: values, attributes: attributes, at: now)
    }

    private func descriptor(name: MetricName, unit: MetricUnit, semantics: MetricSemantics) throws -> MetricDescriptor {
        try MetricDescriptor(
            identity: MetricIdentity(source: "otlp", resource: "host", name: name),
            instrument: .gauge, unit: unit, shape: .scalar, semantics: semantics
        )
    }
}
