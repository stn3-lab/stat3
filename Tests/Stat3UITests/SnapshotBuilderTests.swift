import AppKit
import Foundation
import XCTest
import Stat3Charts
import Stat3Model
import Stat3Sources
@testable import Stat3UI

@MainActor
final class SnapshotBuilderTests: XCTestCase {
    private func makeControllableController() throws -> (controller: AppController, source: TestMetricSource, center: NotificationCenter) {
        UITestSupport.ensureApplication()
        let files = ConfigurationStore(directory: try UITestSupport.tempDirectory(prefix: "stat3-snapshot-builder", in: self))
        try files.saveSettings(.factory)
        let source = TestMetricSource(), center = NotificationCenter()
        return (AppController(files: files, machine: .appleSilicon, workspaceNotificationCenter: center, sourceFactory: { _ in source }), source, center)
    }

    func testNextStalenessDeadlinePicksEarliestFreshSeriesAndIgnoresNonFresh() throws {
        let now = UITestSupport.referenceDate
        XCTAssertNil(SnapshotBuilder.nextStalenessDeadline(for: .empty))
        let cpu = BuiltinMetrics.cpuUtilization, gpu = BuiltinMetrics.gpuUtilization, mem = BuiltinMetrics.memoryUtilization
        let staleAndAged = AppSnapshot(series: [
            makeSeries(cpu, timestamp: now.addingTimeInterval(-30), freshness: .stale(lastSeen: now.addingTimeInterval(-30), reason: .intervalMissed), expectedInterval: 1),
            makeSeries(gpu, timestamp: now.addingTimeInterval(-20), freshness: .aged(lastSeen: now.addingTimeInterval(-20)), expectedInterval: nil),
            makeSeries(mem, timestamp: nil, freshness: .unavailable(reason: .noData), expectedInterval: 1),
        ])
        XCTAssertNil(SnapshotBuilder.nextStalenessDeadline(for: staleAndAged), "only fresh series with a known cadence should arm a staleness timer")

        let earlierTime = now.addingTimeInterval(-1), laterTime = now
        let mixed = AppSnapshot(series: [
            makeSeries(gpu, timestamp: laterTime, freshness: .fresh(receivedAt: laterTime), expectedInterval: 5),
            makeSeries(cpu, timestamp: earlierTime, freshness: .fresh(receivedAt: earlierTime), expectedInterval: 1),
            makeSeries(mem, timestamp: now.addingTimeInterval(-20), freshness: .aged(lastSeen: now.addingTimeInterval(-20)), expectedInterval: nil),
        ])
        XCTAssertEqual(SnapshotBuilder.nextStalenessDeadline(for: mixed), Freshness.staleAfter(lastSeen: earlierTime, cadence: .declared(1)))
    }

    func testSingleShotFreshnessTimerTransitionsStaleWithoutPolling() async throws {
        let (controller, source, _) = try makeControllableController()
        controller.start()
        defer { controller.stop() }
        XCTAssertFalse(controller.freshnessTimer?.isValid == true, "no timer should be armed before any fresh reading arrives")

        let cpu = try BuiltinMetrics.cpuUtilization.descriptor(source: "local", resource: "local"), key = SeriesKey(metric: cpu.identity)
        // With expectedInterval = 1s, staleAfter is lastSeen + 5s (~0.06s from now).
        await source.emit(SourceBatch(descriptors: [cpu], samples: [try Sample(series: key, timestamp: Date().addingTimeInterval(-4.94), value: .scalar(0.5))], expectedIntervals: [key: 1]))

        await assertEventually("emitted sample should arrive as fresh") { controller.snapshot.series.first?.freshness.isFresh == true }
        XCTAssertTrue(controller.freshnessTimer?.isValid == true, "a fresh reading must arm the one-shot staleness timer")

        await assertEventually("the one-shot timer must transition the reading to stale promptly after staleAfter") {
            if case .stale = controller.snapshot.series.first?.freshness { return true }
            return false
        }
        XCTAssertFalse(controller.freshnessTimer?.isValid == true, "once no fresh readings remain, no further timer should stay armed")
    }

    func testSystemAndDisplaySleepSuspendCollectionAndResumeOnlyWhenNotUserPaused() async throws {
        let (controller, source, center) = try makeControllableController()
        controller.start()
        defer { controller.stop() }

        await assertEventually { await source.didStart }
        await assertAsyncEqual(await source.isPaused, false)

        // 1. System sleep suspends collection; wake resumes it.
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertTrue(controller.isSuspendedForPower)
        await assertEventually { await source.isPaused }

        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertFalse(controller.isSuspendedForPower)
        await assertEventually { await !source.isPaused }

        // 2. Display sleep suspends collection; system wake while display stays asleep stays paused.
        center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        await assertEventually { await source.isPaused }
        UITestSupport.post(center, NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification)
        try await Task.sleep(for: .milliseconds(10))
        await assertAsyncEqual(await source.isPaused, true, "dark wake with displays still asleep must keep collection suspended")

        center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        await assertEventually { await !source.isPaused }

        // 3. User-paused collection must NOT resume after system or display wake.
        controller.togglePause()
        await assertEventually { await source.isPaused }
        UITestSupport.post(center, NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification)
        try await Task.sleep(for: .milliseconds(10))
        await assertAsyncEqual(await source.isPaused, true, "wake must not resume user-paused collection")
        XCTAssertTrue(controller.effectivePaused)

        // 4. Stopping cleans up power observers.
        controller.stop()
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        XCTAssertFalse(controller.isSuspendedForPower)
    }

    private func makeSeries(_ metric: BuiltinMetric, timestamp: Date?, freshness: Freshness, expectedInterval: TimeInterval?) -> ChartSeries {
        UITestSupport.series(metric, points: timestamp.map { [ChartPoint(timestamp: $0, value: 0.5)] } ?? [], freshness: freshness, expectedInterval: expectedInterval)
    }

    func testBuildPreservesOrderedPointsLatestAndFreshnessForWrappedReadingRing() throws {
        let now = UITestSupport.referenceDate, descriptor = try BuiltinMetrics.cpuUtilization.descriptor(source: "local", resource: "local")
        let key = SeriesKey(metric: descriptor.identity)
        var ring = ReadingRing(capacity: 4)
        for step in 0..<6 { ring.append(ChartPoint(timestamp: now.addingTimeInterval(Double(step - 5)), value: Double(step) * 0.125)) }
        let state = SeriesState(ring: ring, descriptor: descriptor)
        func buildSeries(at time: Date) -> [ChartSeries] { SnapshotBuilder.series(from: [key: state], unavailable: [:], expectedIntervals: [:], displays: [:], at: time) }

        let built = try XCTUnwrap(buildSeries(at: now).first)
        XCTAssertTrue(built.points.map(\.value) == [0.25, 0.375, 0.5, 0.625] && built.latest == built.points.last && built.latest == state.latest && built.freshness == .fresh(receivedAt: now))
        XCTAssertEqual(try XCTUnwrap(buildSeries(at: now.addingTimeInterval(10)).first).freshness, .stale(lastSeen: now, reason: .intervalMissed))
    }

    func testWrappedReadingRingCachesOrderedPointsAcrossBuildsAndInvalidatesOnAppend() throws {
        let now = UITestSupport.referenceDate, descriptor = try BuiltinMetrics.cpuUtilization.descriptor(source: "local", resource: "local")
        let key = SeriesKey(metric: descriptor.identity)
        var state = SeriesState(ring: ReadingRing(capacity: 4), descriptor: descriptor)
        for step in 0..<6 { state.append(ChartPoint(timestamp: now.addingTimeInterval(Double(step)), value: Double(step))) }
        XCTAssertTrue(state.needsOrderedPointsCache && state.ring.orderedPoints == nil)

        let cached = state.cachedPoints(), cachedAddress = cached.withUnsafeBufferPointer(\.baseAddress)
        XCTAssertTrue(!state.needsOrderedPointsCache && cached.map(\.value) == [2, 3, 4, 5])
        func buildPoints(_ s: SeriesState) throws -> [ChartPoint] {
            try XCTUnwrap(SnapshotBuilder.series(from: [key: s], unavailable: [:], expectedIntervals: [key: 1], displays: [:], at: now.addingTimeInterval(6)).first?.points)
        }
        let first = try buildPoints(state), second = try buildPoints(state)
        XCTAssertTrue(first.map(\.value) == [2, 3, 4, 5] && first.withUnsafeBufferPointer(\.baseAddress) == cachedAddress && second.withUnsafeBufferPointer(\.baseAddress) == cachedAddress)

        // Forward wrap, same-timestamp replacement, and out-of-order insertion invalidate cache and stay chronological.
        for (offset, value, expected): (TimeInterval, Double, [Double]) in [(6, 6, [3, 4, 5, 6]), (6, 6.5, [3, 4, 5, 6.5]), (4.5, 4.5, [4, 4.5, 5, 6.5])] {
            state.cachedPoints()
            state.append(ChartPoint(timestamp: now.addingTimeInterval(offset), value: value))
            XCTAssertNil(state.ring.orderedPoints)
            XCTAssertEqual(try buildPoints(state).map(\.value), expected)
        }
    }

    func testSeriesStateCachesInferredCadenceAndInvalidatesOnAppend() throws {
        let now = UITestSupport.referenceDate
        let descriptor = try MetricDescriptor(
            identity: MetricIdentity(source: "otlp", resource: "worker-1", name: "ai.tokens.rate"),
            instrument: .gauge, unit: .one, shape: .scalar, semantics: .rate
        )
        let key = SeriesKey(metric: descriptor.identity)
        var state = SeriesState(ring: ReadingRing(capacity: 16), descriptor: descriptor)
        for step in 0..<5 { state.append(ChartPoint(timestamp: now.addingTimeInterval(Double(step) * 3), value: Double(step))) }

        XCTAssertNil(state.cachedObservedCadence)
        // Declared cadence bypasses observed cache computation.
        XCTAssertEqual(state.resolveCadence(declared: 2), .declared(2))
        XCTAssertNil(state.cachedObservedCadence)

        // Undeclared series caches inferred cadence once and reuses it in snapshot staleness checks.
        let inferred = state.resolveCadence(declared: nil)
        XCTAssertEqual(inferred, .observed(3))
        XCTAssertEqual(state.cachedObservedCadence, .observed(3))

        let built = SnapshotBuilder.series(
            orderedKeys: [key], from: [key: state], unavailable: [:], expectedIntervals: [:], displays: [:],
            at: now.addingTimeInterval(13)
        )
        let snapshot = AppSnapshot(series: built, generatedAt: now.addingTimeInterval(13)).withCachedCadences([key: inferred])
        XCTAssertEqual(
            SnapshotBuilder.nextStalenessDeadline(for: snapshot),
            Freshness.staleAfter(lastSeen: now.addingTimeInterval(12), cadence: .observed(3))
        )

        // Appending a new point invalidates the cached observed cadence so the next resolution reflects new spacing.
        state.append(ChartPoint(timestamp: now.addingTimeInterval(13), value: 5))
        XCTAssertNil(state.cachedObservedCadence)
        let updated = state.resolveCadence(declared: nil)
        XCTAssertEqual(state.cachedObservedCadence, updated)
    }

    func testPendingWriteBufferSingleStorageOrderPerSeriesQueryAndTrimCap() throws {
        let base = UITestSupport.referenceDate
        let cpuDesc = try BuiltinMetrics.cpuUtilization.descriptor(source: "local", resource: "local")
        let gpuDesc = try BuiltinMetrics.gpuUtilization.descriptor(source: "local", resource: "local")
        let memDesc = try BuiltinMetrics.memoryUtilization.descriptor(source: "local", resource: "local")
        let cpuKey = SeriesKey(metric: cpuDesc.identity), gpuKey = SeriesKey(metric: gpuDesc.identity), memKey = SeriesKey(metric: memDesc.identity)

        var buffer = PendingWriteBuffer()
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(buffer.sampleCount, 0)

        let batch1: [Sample] = [
            try Sample(series: cpuKey, timestamp: base.addingTimeInterval(1), value: .scalar(0.1)),
            try Sample(series: gpuKey, timestamp: base.addingTimeInterval(1), value: .scalar(0.2)),
            try Sample(series: cpuKey, timestamp: base.addingTimeInterval(2), value: .scalar(0.3)),
        ]
        let batch2: [Sample] = [
            try Sample(series: memKey, timestamp: base.addingTimeInterval(3), value: .scalar(0.4)),
            try Sample(series: gpuKey, timestamp: base.addingTimeInterval(4), value: .scalar(0.5)),
            try Sample(series: cpuKey, timestamp: base.addingTimeInterval(5), value: .scalar(0.6)),
        ]
        buffer.append(descriptors: [cpuDesc, gpuDesc], samples: batch1, expectedIntervals: [cpuKey: 1, gpuKey: 2], at: base.addingTimeInterval(2))
        buffer.append(descriptors: [memDesc], samples: batch2, expectedIntervals: [memKey: 5], at: base.addingTimeInterval(5))

        // Exact insertion order preserved across batches.
        XCTAssertEqual(buffer.sampleCount, 6)
        XCTAssertEqual(buffer.samples.map(\.series), [cpuKey, gpuKey, cpuKey, memKey, gpuKey, cpuKey])
        XCTAssertEqual(Set(buffer.seriesKeys), Set([cpuKey, gpuKey, memKey]))
        XCTAssertEqual(buffer.oldestBufferedAt, base.addingTimeInterval(2))

        // Per-series windowed queries return exact points in insertion order.
        XCTAssertEqual(buffer.points(for: cpuKey, from: base, to: base.addingTimeInterval(10)).map(\.value), [0.1, 0.3, 0.6])
        XCTAssertEqual(buffer.points(for: cpuKey, from: base.addingTimeInterval(2), to: base.addingTimeInterval(4)).map(\.value), [0.3])
        XCTAssertEqual(buffer.points(for: gpuKey, from: base, to: base.addingTimeInterval(10)).map(\.value), [0.2, 0.5])
        XCTAssertTrue(buffer.points(for: gpuKey, from: base.addingTimeInterval(10), to: base.addingTimeInterval(1)).isEmpty)

        // Trim to cap drops oldest 3 samples, keeping [mem(3), gpu(4), cpu(5)] and pruning dropped metadata cleanly.
        buffer.trim(to: 3)
        XCTAssertEqual(buffer.sampleCount, 3)
        XCTAssertEqual(buffer.samples.map(\.series), [memKey, gpuKey, cpuKey])
        XCTAssertEqual(buffer.points(for: cpuKey, from: base, to: base.addingTimeInterval(10)).map(\.value), [0.6])
        XCTAssertEqual(buffer.points(for: gpuKey, from: base, to: base.addingTimeInterval(10)).map(\.value), [0.5])
        XCTAssertEqual(buffer.points(for: memKey, from: base, to: base.addingTimeInterval(10)).map(\.value), [0.4])

        // Trim to 1 leaves only cpu(5) and prunes descriptors + expectedIntervals for evicted series.
        buffer.trim(to: 1)
        XCTAssertEqual(buffer.sampleCount, 1)
        XCTAssertEqual(Set(buffer.seriesKeys), Set([cpuKey]))
        XCTAssertEqual(Set(buffer.descriptors.keys), Set([cpuDesc.identity]))
        XCTAssertEqual(Set(buffer.expectedIntervals.keys), Set([cpuKey]))
        XCTAssertEqual(buffer.points(for: cpuKey, from: base, to: base.addingTimeInterval(10)).map(\.value), [0.6])
        XCTAssertTrue(buffer.points(for: gpuKey, from: base, to: base.addingTimeInterval(10)).isEmpty)

        buffer.clear()
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(buffer.sampleCount, 0)
        XCTAssertTrue(buffer.seriesKeys.isEmpty)
        XCTAssertNil(buffer.oldestBufferedAt)
    }
}
