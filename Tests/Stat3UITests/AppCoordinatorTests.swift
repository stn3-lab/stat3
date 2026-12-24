import AppKit
import Foundation
import os
import SQLite3
import XCTest
@testable import Stat3UI
import Stat3Charts
import Stat3Model
@testable import Stat3Sources
@testable import Stat3Store

final class AppCoordinatorTests: XCTestCase {
    private typealias U = UITestSupport
    private var directory: URL!
    private let cpuRef = MetricRef.local(BuiltinMetrics.cpuUtilization.name)

    override func setUpWithError() throws { directory = try U.tempDirectory(prefix: "stat3-coordinator", in: self) }

    private func makeCoordinator(
        source: any MetricSource = TestMetricSource(), otlpReceiver: OTLPReceiver? = nil, maximumPoints: Int = 1_800,
        maxExternal: Int = AppCoordinator.defaultMaximumExternalSeries, extStaleness: TimeInterval = AppCoordinator.defaultExternalSeriesStaleness,
        localStaleness: TimeInterval = AppCoordinator.defaultLocalEphemeralStaleness, maintenanceInterval: TimeInterval = AppCoordinator.defaultMaintenanceInterval,
        writeFlushInterval: TimeInterval = AppCoordinator.defaultWriteFlushInterval,
        writeFlushSampleThreshold: Int = AppCoordinator.defaultWriteFlushSampleThreshold,
        maximumPendingWriteSamples: Int? = nil,
        retention: RetentionPolicy = RetentionPolicy(), declarations: [SourceDeclaration]? = nil, onSnapshot: @escaping @Sendable (AppSnapshot) -> Void = { _ in }
    ) -> AppCoordinator {
        AppCoordinator(directory: directory, source: source, otlpReceiver: otlpReceiver, hostResource: "local", maximumPoints: maximumPoints,
                       maximumExternalSeries: maxExternal, externalSeriesStaleness: extStaleness, localEphemeralStaleness: localStaleness,
                       maintenanceInterval: maintenanceInterval, writeFlushInterval: writeFlushInterval,
                       writeFlushSampleThreshold: writeFlushSampleThreshold, maximumPendingWriteSamples: maximumPendingWriteSamples,
                       retentionPolicy: retention, declarations: declarations, onSnapshot: onSnapshot)
    }
    private func withStopped(_ c: AppCoordinator, _ body: () async throws -> Void) async throws {
        let result: Result<Void, Error>
        do {
            try await body()
            result = .success(())
        } catch { result = .failure(error) }
        await c.stop()
        try result.get()
    }
    private func withStartedCoordinator(
        source: any MetricSource = TestMetricSource(), maximumPoints: Int = 1_800,
        extStaleness: TimeInterval = AppCoordinator.defaultExternalSeriesStaleness, localStaleness: TimeInterval = AppCoordinator.defaultLocalEphemeralStaleness,
        maintenanceInterval: TimeInterval = AppCoordinator.defaultMaintenanceInterval,
        writeFlushInterval: TimeInterval = AppCoordinator.defaultWriteFlushInterval,
        writeFlushSampleThreshold: Int = AppCoordinator.defaultWriteFlushSampleThreshold,
        retention: RetentionPolicy = RetentionPolicy(),
        declarations: [SourceDeclaration]? = nil, _ body: (AppCoordinator) async throws -> Void
    ) async throws {
        let c = makeCoordinator(source: source, maximumPoints: maximumPoints, extStaleness: extStaleness, localStaleness: localStaleness,
                                maintenanceInterval: maintenanceInterval, writeFlushInterval: writeFlushInterval,
                                writeFlushSampleThreshold: writeFlushSampleThreshold, retention: retention, declarations: declarations)
        await c.start()
        try await withStopped(c) { try await body(c) }
    }
    private func withRecordingCoordinator(
        source: any MetricSource = TestMetricSource(), otlpReceiver: OTLPReceiver? = nil, paused: Bool = false, autoStart: Bool = true,
        _ body: (AppCoordinator, OSAllocatedUnfairLock<[AppSnapshot]>) async throws -> Void
    ) async throws {
        let snapshots = OSAllocatedUnfairLock<[AppSnapshot]>(initialState: [])
        let c = makeCoordinator(source: source, otlpReceiver: otlpReceiver) { s in snapshots.withLock { $0.append(s) } }
        if paused { await c.setPaused(true) }
        if autoStart { await c.start() }
        try await withStopped(c) { try await body(c, snapshots) }
    }
    private func builtin(_ metric: BuiltinMetric = BuiltinMetrics.cpuUtilization, resource: ResourceID = "local") throws -> MetricDescriptor { try metric.descriptor(source: "local", resource: resource) }
    private func customDescriptor(_ name: String, source: SourceID = "otlp", resource: ResourceID = "host", counter: Bool = false, unit: MetricUnit? = nil, semantics: MetricSemantics? = nil) throws -> MetricDescriptor {
        try MetricDescriptor(identity: MetricIdentity(source: source, resource: resource, name: MetricName(rawValue: name)),
                             instrument: counter ? .sum : .gauge, temporality: counter ? .cumulative : .unspecified, isMonotonic: counter,
                             unit: unit ?? (counter ? .bytesPerSecond : .count), shape: .scalar, semantics: semantics ?? (counter ? .rate : .count))
    }
    private func scalarBatch(_ items: [(MetricDescriptor, MetricAttributes, Date, Double, TimeInterval?)], unavailable: [MetricIdentity: UnavailableReason] = [:]) throws -> SourceBatch {
        var descriptors: [MetricDescriptor] = [], seen: Set<MetricIdentity> = [], samples: [Sample] = [], intervals: [SeriesKey: TimeInterval] = [:]
        for (descriptor, attrs, timestamp, value, interval) in items {
            if seen.insert(descriptor.identity).inserted { descriptors.append(descriptor) }
            let key = SeriesKey(metric: descriptor.identity, attributes: attrs)
            samples.append(try Sample(series: key, timestamp: timestamp, value: .scalar(value)))
            if let interval { intervals[key] = interval }
        }
        return SourceBatch(descriptors: descriptors, samples: samples, expectedIntervals: intervals, unavailable: unavailable)
    }
    private func ingest(_ c: AppCoordinator, _ d: MetricDescriptor, _ readings: [(Date, Double)], attributes: MetricAttributes = [:], interval: TimeInterval? = 1, now: Date = Date()) async throws {
        await c.ingest(try scalarBatch(readings.map { (d, attributes, $0.0, $0.1, interval) }), now: now)
    }
    private func ingest(_ c: AppCoordinator, _ items: [(MetricDescriptor, MetricAttributes, Date, Double, TimeInterval?)], unavailable: [MetricIdentity: UnavailableReason] = [:], now: Date = Date()) async throws {
        await c.ingest(try scalarBatch(items, unavailable: unavailable), now: now)
    }
    private func ingest(_ c: AppCoordinator, _ d: MetricDescriptor, _ value: Double, at timestamp: Date = Date(), interval: TimeInterval? = 1, now: Date? = nil) async throws {
        try await ingest(c, d, [(timestamp, value)], interval: interval, now: now ?? timestamp)
    }
    private func seriesKeys(_ c: AppCoordinator) async -> Set<SeriesKey> { Set(await c.currentSnapshot().series.map(\.key)) }
    private func assertStoreError(_ c: AppCoordinator, isNil: Bool = true, file: StaticString = #filePath, line: UInt = #line) async {
        let err = await c.currentSnapshot().storeError
        if isNil { XCTAssertNil(err, file: file, line: line) } else { XCTAssertNotNil(err, file: file, line: line) }
    }
    private func withHistoryStore<T>(_ body: (MetricStore) throws -> T) throws -> T {
        let store = try MetricStore(url: directory.appendingPathComponent("history.sqlite"))
        defer { store.close() }
        return try body(store)
    }
    private func storeLatest(_ id: MetricIdentity) throws -> Double? { try withHistoryStore { try $0.latest(for: SeriesKey(metric: id))?.point.value } }
    private func requireSnapshot(_ c: AppCoordinator, timeout: TimeInterval = 2, file: StaticString = #filePath, line: UInt = #line, where pred: (AppSnapshot) -> Bool) async throws -> AppSnapshot {
        var matched: AppSnapshot?
        _ = await waitUntil(timeout: timeout) {
            let s = await c.currentSnapshot()
            guard pred(s) else { return false }
            matched = s
            return true
        }
        return try XCTUnwrap(matched, file: file, line: line)
    }

    /// Global `Pause Sampling` stops process tables and pauses/resumes `LocalSystemSource` through `MultiplexedSource`.
    func testPausingControlsProcessSamplesAndLocalSystemSource() async throws {
        let source = TestMetricSource(processes: [ProcessSample(pid: 1, name: "stat3", cpuFraction: 0.1, memoryBytes: 1_024)])
        let coordinator = makeCoordinator(source: source)
        await assertAsyncEqual(await coordinator.processes()?.count, 1)
        for (paused, expected) in [(true, nil as Int?), (false, 1)] {
            await coordinator.setPaused(paused)
            await assertAsyncEqual(await coordinator.processes()?.count, expected, "paused coordinator must not sample processes")
            await assertAsyncEqual(await source.isPaused, paused)
        }
        try await withRecordingCoordinator(source: MultiplexedSource(sources: [LocalSystemSource(interval: 0.05)])) { live, snapshots in
            await assertEventually("local source should emit before pausing") { snapshots.withLock(\.count) > 0 }
            await live.setPaused(true)
            try? await Task.sleep(for: .milliseconds(20))
            let pausedCount = snapshots.withLock(\.count)
            try? await Task.sleep(for: .milliseconds(130))
            XCTAssertEqual(snapshots.withLock(\.count), pausedCount, "paused LocalSystemSource must not emit batches through MultiplexedSource")
            await live.setPaused(false)
            await assertEventually("resumed LocalSystemSource must resume emitting batches") { snapshots.withLock(\.count) > pausedCount }
        }
    }

    /// R4 runtime proof: ticks while public-IP lookup is off make no lookup; enabling it fetches.
    func testPublicIPFetchRunsOnlyAfterTheSwitchTurnsOn() async throws {
        let source = TestMetricSource()
        try await withRecordingCoordinator(source: source) { coordinator, snapshots in
            let baseline = snapshots.withLock(\.count)
            for _ in 0..<3 { await source.push() }
            await assertEventually("three disabled batches consumed") { snapshots.withLock(\.count) >= baseline + 3 }
            await assertAsyncEqual(await source.fetchCount, 0, "a disabled public-IP switch must not fetch")
            await coordinator.setPublicIPEnabled(true)
            await assertEventually("an enabled switch must fetch") { await source.fetchCount > 0 }
        }
    }

    func testPublicIPToggleCompletionAndOptOutWhilePausedAndLive() async throws {
        let source = TestMetricSource()
        await source.suspendPublicIPFetch()
        try await withRecordingCoordinator(source: source, paused: true) { coordinator, emitted in
            await assertAsyncEqual(await source.fetchCount, 0)
            XCTAssertNil(emitted.withLock { $0.last?.publicIP })
            func toggle(_ enabled: Bool, _ msg: String) async {
                let before = emitted.withLock(\.count)
                await coordinator.setPublicIPEnabled(enabled)
                XCTAssertGreaterThan(emitted.withLock(\.count), before, msg)
            }
            await toggle(true, "enabling public IP must publish immediately")
            await assertEventually("enabling public IP must start fetch even while paused") { await source.fetchCount == 1 }
            let address = PublicIPAddresses(ipv4: "203.0.113.42"), beforeComplete = emitted.withLock(\.count)
            await source.resumePublicIPFetch(with: address)
            await assertEventually("completing public IP fetch must publish snapshot immediately") { emitted.withLock { $0.count > beforeComplete && $0.last?.publicIP == address } }
            await toggle(false, "disabling public IP must publish immediately")
            await assertAsyncEqual(await source.fetchCount, 1)
            XCTAssertNil(emitted.withLock { $0.last?.publicIP })
        }
        let liveSource = TestMetricSource()
        await liveSource.suspendPublicIPFetch()
        try await withStartedCoordinator(source: liveSource) { live in
            await live.setPublicIPEnabled(true)
            await liveSource.push()
            await assertEventually("enabling public IP must start the fetch") { await liveSource.fetchCount == 1 }
            await live.setPublicIPEnabled(false)
            await liveSource.resumePublicIPFetch(with: PublicIPAddresses(ipv4: "198.51.100.7"))
            try? await Task.sleep(for: .milliseconds(15))
            await assertAsyncNil(await live.currentSnapshot().publicIP, "a late in-flight fetch must never repopulate publicIP after opt-out")
        }
    }

    func testPublicIPRetriesImmediatelyOnNetworkChangeAndUsesShorterUnreachableBackoff() async throws {
        let source = TestMetricSource(), wifi = U.iface("en0", ip: "192.168.1.5", wifi: true), vpn = U.iface("ipsec0", service: "VPN", ip: "10.8.0.2", vpn: true)
        let offline = NetworkDetails(interfaces: [], location: nil), onWiFi = NetworkDetails(interfaces: [wifi], location: nil), onVPN = NetworkDetails(interfaces: [wifi, vpn], location: nil)
        try await withStartedCoordinator(source: source) { coordinator in
            func checkSchedule(_ checks: [(TimeInterval, Int, Bool, String)]) async {
                let base = Date()
                for (offset, count, waitForInc, msg) in checks {
                    await coordinator.schedulePublicIPFetch(now: base.addingTimeInterval(offset))
                    if waitForInc { await assertEventually(msg) { await source.fetchCount == count } }
                    try? await Task.sleep(for: .milliseconds(20))
                    if !waitForInc { await assertAsyncEqual(await source.fetchCount, count, msg) }
                }
            }
            func pushNetwork(_ details: NetworkDetails) async throws {
                await source.push(SourceDetails(network: details))
                _ = try await requireSnapshot(coordinator) { $0.network == details }
            }
            await source.setPublicIPResult(PublicIPAddresses(failure: .unreachable))
            await source.push(SourceDetails(network: offline))
            try await pushNetwork(onWiFi)
            await assertAsyncEqual(await source.fetchCount, 0, "disabled public IP must make zero outbound requests on interface changes")
            try await pushNetwork(offline)
            await coordinator.setPublicIPEnabled(true)
            _ = try await requireSnapshot(coordinator) { $0.publicIP == PublicIPAddresses(failure: .unreachable) }
            await assertAsyncEqual(await source.fetchCount, 1)
            await source.push(SourceDetails(network: offline))
            await checkSchedule([(20, 1, false, "unreachable backoff before 30s"), (31, 2, true, "unreachable retry after 30s")])
            let recovered = PublicIPAddresses(ipv4: "203.0.113.42")
            await source.setPublicIPResult(recovered)
            await source.push(SourceDetails(network: onWiFi))
            _ = try await requireSnapshot(coordinator) { $0.publicIP == recovered }
            await assertAsyncEqual(await source.fetchCount, 3)
            await checkSchedule([(60, 3, false, "reachable no refetch at 60s"), (305, 4, true, "reachable refresh after 300s")])
            await source.push(SourceDetails(network: onVPN))
            await assertEventually("interface change must refresh public IP immediately") { await source.fetchCount == 5 }
        }
    }

    func testPublicIPNilResultDoesNotSpinRetriesPerBatch() async throws {
        let source = TestMetricSource()
        await source.setPublicIPResult(nil)
        try await withRecordingCoordinator(source: source) { coordinator, snapshots in
            await coordinator.setPublicIPEnabled(true)
            await assertEventually("initial public IP probe runs once") { await source.fetchCount == 1 }
            try? await Task.sleep(for: .milliseconds(20))
            let before = snapshots.withLock(\.count)
            for _ in 0..<4 { await source.push() }
            await assertEventually("all four batches consumed") { snapshots.withLock(\.count) >= before + 4 }
            try? await Task.sleep(for: .milliseconds(30))
            await assertAsyncEqual(await source.fetchCount, 1, "nil public IP result must record fetch timestamp and not spin per batch")
        }
    }

    func testIngestOrderingCapacityUnavailabilityHistoryAndRevisionTracking() async throws {
        let now = Date(), older = now.addingTimeInterval(-10), cpu = try builtin(), disk = try builtin(BuiltinMetrics.diskIO)
        let ordered = makeCoordinator()
        try await ingest(ordered, try customDescriptor("custom.out.of.order"), [(now, 1), (older, 2)], interval: nil)
        let orderedSeries = try await unwrapAsync(await ordered.currentSnapshot().series.first)
        XCTAssertTrue(orderedSeries.latest == ChartPoint(timestamp: now, value: 1) && orderedSeries.points.map(\.timestamp) == [older, now])
        let bounded = makeCoordinator(maximumPoints: 3)
        for index in 0..<6 { try await ingest(bounded, cpu, [(now.addingTimeInterval(Double(index)), Double(index))]) }
        await assertAsyncEqual(await bounded.currentSnapshot().series.first?.points.map(\.value), [3, 4, 5])
        await bounded.stop()
        let unavailableCoord = makeCoordinator()
        await unavailableCoord.ingest(SourceBatch(descriptors: [cpu], samples: [], unavailable: [cpu.identity: .permissionDenied]))
        let unSnap = await unavailableCoord.currentSnapshot()
        XCTAssertTrue(unSnap.series.isEmpty && unSnap.reading(for: cpuRef).isEmpty && unSnap.unavailable[cpu.identity] == .permissionDenied)
        await unavailableCoord.stop()
        try await withStartedCoordinator { coordinator in
            let initial = await coordinator.currentSnapshot()
            await assertAsyncNil(await coordinator.currentSnapshot(ifChangedSince: initial.revision))
            try await ingest(coordinator, [(cpu, [:], now, 0.42, 1), (disk, ["direction": "read"], now, 2_000_000, 1)])
            let changed = try await unwrapAsync(await coordinator.currentSnapshot(ifChangedSince: initial.revision))
            await coordinator.flush()
            XCTAssertTrue(try changed.revision > initial.revision && changed.series.count == 2 && changed.reading(for: cpuRef).primaryValue == 0.42 && changed.series.allSatisfy(\.isAvailable) && storeLatest(cpu.identity) == 0.42)
        }
    }

    func testACumulativeTotalIsStoredAsItsRate() async throws {
        try await withStartedCoordinator { coordinator in
            let descriptor = try customDescriptor("custom.network.bytes", counter: true), start = Date().addingTimeInterval(-30)
            func send(_ desc: MetricDescriptor, _ total: Double, at offset: TimeInterval) async throws {
                try await ingest(coordinator, desc, [(start.addingTimeInterval(offset), total)], interval: nil)
            }
            for (offset, total, expectedRate) in [(0.0, 1_000.0, nil as Double?), (2.0, 1_400.0, 200.0), (4.0, 50.0, 25.0)] {
                try await send(descriptor, total, at: offset)
                let snap = await coordinator.currentSnapshot()
                if let expectedRate { XCTAssertTrue(snap.series.first?.latest?.value == expectedRate && snap.series.first?.display.format == .bytesPerSecond) }
                else { XCTAssertTrue(snap.series.isEmpty, "one total is not a rate") }
            }
            await coordinator.flush()
            XCTAssertEqual(try storeLatest(descriptor.identity), 25, "the store holds rates, not totals")

            let late = try customDescriptor("custom.late.bytes", counter: true)
            for (total, offset) in [(1_100.0, 10.0), (1_050.0, 9.0), (1_300.0, 12.0)] { try await send(late, total, at: offset) }
            await assertAsyncEqual(await coordinator.currentSnapshot().series.first { $0.key.metric == late.identity }?.latest?.value, 100)

            let omitted = try customDescriptor("custom.omitted.bytes", counter: true), omittedKey = SeriesKey(metric: omitted.identity)
            try await send(omitted, 1_000, at: 20)
            await coordinator.ingest(SourceBatch(descriptors: [], samples: [try Sample(series: omittedKey, timestamp: start.addingTimeInterval(22), value: .scalar(1_400))]), now: start.addingTimeInterval(22))
            await assertAsyncEqual(await coordinator.currentSnapshot().series.first { $0.key == omittedKey }?.latest?.value, 200, "follow-up batch omitting repeated descriptor must still convert cumulative counter to rate")
        }
    }

    func testCounterRateDifferencerDropsNegativeTotalsRecoversBackwardClockAndHandlesDuplicateDescriptors() throws {
        var differencer = CounterRateDifferencer(), start = UITestSupport.referenceDate
        func assertRate(_ batch: SourceBatch, expected: Double, _ message: String = "expected scalar rate", line: UInt = #line) {
            guard batch.samples.count == 1, case .scalar(let rate) = batch.samples[0].value else { return XCTFail(message, line: line) }
            XCTAssertEqual(rate, expected, accuracy: 0.001, line: line)
        }
        func run(_ name: String, usePointAsNow: Bool = false, _ steps: [(TimeInterval, Double, Double?, String)]) throws {
            let desc = try customDescriptor(name, counter: true)
            for (offset, total, expected, msg) in steps {
                let t = start.addingTimeInterval(offset), batch = differencer.rates(for: try scalarBatch([(desc, [:], t, total, nil)]), now: usePointAsNow ? t : start)
                if let expected { assertRate(batch, expected: expected, msg) } else { XCTAssertTrue(batch.samples.isEmpty, msg) }
                if !usePointAsNow && offset == 0 { XCTAssertEqual(differencer.count, 0) }
            }
        }
        try run("custom.tokens.total", [(0, -50, nil, ""), (1, 1_000, nil, ""), (3, 1_400, 200, "rate"), (5, -10, nil, "negative dropped"), (7, 1_800, 100, "rate")])
        try run("custom.clock.bytes", usePointAsNow: true, [(0, 1_000, nil, ""), (-600, 1_200, nil, ""), (-598, 1_500, 150, "backward recovery")])
        let dupRate = try customDescriptor("custom.dup.bytes", counter: true), dupGauge = try customDescriptor("custom.dup.bytes"), dupKey = SeriesKey(metric: dupRate.identity)
        assertRate(differencer.rates(for: SourceBatch(descriptors: [dupGauge, dupRate], samples: [
            try Sample(series: dupKey, timestamp: start, value: .scalar(100)), try Sample(series: dupKey, timestamp: start.addingTimeInterval(2), value: .scalar(500)),
        ]), now: start), expected: 200)
    }

    func testClampedWindowFrameRecoversDisconnectedAndOversizedWindows() throws {
        let main = NSRect(x: 0, y: 0, width: 1_440, height: 900), secondary = NSRect(x: 1_440, y: 0, width: 1_920, height: 1_080), validOnSecondary = NSRect(x: 1_600, y: 100, width: 800, height: 600)
        XCTAssertTrue(main.contains(try XCTUnwrap(AppController.clampedWindowFrame(NSRect(x: 2_000, y: 200, width: 800, height: 600), screens: [main]))))
        for (input, screens, expected) in [(NSRect(x: -100, y: -100, width: 1_600, height: 1_000), [main], main), (validOnSecondary, [main, secondary], validOnSecondary)] {
            XCTAssertEqual(AppController.clampedWindowFrame(input, screens: screens), expected)
        }
    }

    func testASourceThatDeclaresNoCadenceIsAgedThenObserved() async throws {
        try await withStartedCoordinator { coordinator in
            let now = Date(), descriptor = try BuiltinMetrics.cpuUtilization.descriptor(source: "otlp", resource: "host")
            try await ingest(coordinator, descriptor, [(now.addingTimeInterval(-20), 0.5)], interval: nil)
            let aged = await coordinator.currentSnapshot()
            await assertAsyncNotNil(await coordinator.currentSnapshot(ifChangedSince: aged.revision))
            XCTAssertTrue(aged.series.first?.freshness == .aged(lastSeen: now.addingTimeInterval(-20)) && (aged.series.first?.isAvailable ?? false))
            try await ingest(coordinator, descriptor, [(now.addingTimeInterval(-10), 0.6)], interval: nil)
            await assertAsyncEqual(await coordinator.currentSnapshot().series.first?.freshness, .fresh(receivedAt: now.addingTimeInterval(-10)))
        }
    }

    func testHistoryReadsWindowsAndMarksStoppedSourcePointsStale() async throws {
        try await withStartedCoordinator { coordinator in
            let now = Date(), cpu = try builtin()
            try await ingest(coordinator, cpu, [(now.addingTimeInterval(-7_200), 0.1), (now.addingTimeInterval(-1_800), 0.2), (now, 0.3)])
            let (hour, day, missing, stoppedHist) = await (
                coordinator.history(for: [cpuRef], window: .hour, now: now), coordinator.history(for: [cpuRef], window: .day, now: now),
                coordinator.history(for: [cpuRef], window: .hour, now: now.addingTimeInterval(86_400)), coordinator.history(for: [cpuRef], window: .day, now: now.addingTimeInterval(3_600))
            )
            XCTAssertTrue(hour.primary?.points.compactMap(\.value) == [0.2, 0.3] && day.primary?.points.count == 3 && day.primary?.latest?.value == 0.3
                          && missing.series.count == 1 && missing.primary?.points.isEmpty == true && missing.primary?.freshness == .unavailable(reason: .noData))
            let stopped = try XCTUnwrap(stoppedHist.primary)
            XCTAssertTrue(stopped.latest?.value == 0.3 && !stopped.isAvailable)
            guard case .stale = stopped.freshness else { return XCTFail("expected stale, got \(stopped.freshness)") }
        }
    }

    func testHistoryKeepsTheCallersReferenceOrder() async throws {
        try await withStartedCoordinator { coordinator in
            let now = Date(), user = try builtin(BuiltinMetrics.cpuUser), system = try builtin(BuiltinMetrics.cpuSystem)
            try await ingest(coordinator, [(user, [:], now, 0.2, 1), (system, [:], now, 0.1, 1)])
            let userRef = MetricRef.local(BuiltinMetrics.cpuUser.name), sysRef = MetricRef.local(BuiltinMetrics.cpuSystem.name)
            for refs in [[userRef, sysRef], [sysRef, userRef]] {
                await assertAsyncEqual(await coordinator.history(for: refs, window: .hour, now: now.addingTimeInterval(2)).series.map(\.key.metric.name), refs.map(\.name))
            }
        }
    }

    func testProcessesNeedABaselineThenReturnRows() async throws {
        try await withStartedCoordinator(source: LocalSystemSource(interval: 0.05)) { coordinator in
            await assertAsyncNil(await coordinator.processes(), "no delta exists on the first frame")
            var second: [ProcessSample]?
            await assertEventually {
                second = await coordinator.processes()
                return second != nil
            }
            XCTAssertFalse(try XCTUnwrap(second).isEmpty)
        }
    }

    func testAFreshCoordinatorSeedsItsHistoryFromTheStore() async throws {
        let cpu = try builtin()
        try await withStartedCoordinator { try await self.ingest($0, cpu, [(Date(), 0.42)]) }
        try await withStartedCoordinator { second in
            let seeded = await second.currentSnapshot().reading(for: cpuRef)
            XCTAssertTrue(seeded.series.count == 1 && abs((seeded.primaryValue ?? -1) - 0.42) < 0.0001)
        }
        try await withRecordingCoordinator(paused: true) { _, emitted in
            let received = emitted.withLock { $0 }
            XCTAssertFalse(received.isEmpty, "start() must emit an initial snapshot even when launched paused")
            XCTAssertEqual(try XCTUnwrap(received.last).reading(for: cpuRef).primaryValue ?? -1, 0.42, accuracy: 0.0001)
        }
    }

    func testDemandReachesSourceGatesDetailsAndHonorsReentrancyBeforePublicIPFetch() async throws {
        let source = TestMetricSource()
        try await withRecordingCoordinator(source: source, autoStart: false) { coordinator, snapshots in
            await coordinator.setDemand(.idle)
            await assertAsyncEqual(await source.lastDemand, .idle)
            await coordinator.start()
            func pushAndWait() async {
                let before = snapshots.withLock(\.count)
                await source.push()
                await assertEventually { snapshots.withLock(\.count) > before }
            }
            await pushAndWait()
            await assertAsyncEqual(await source.detailRequests, 0, "nothing on screen lists interfaces, so the details are not read")
            await coordinator.setDemand(.all)
            await pushAndWait()
            await assertAsyncEqual(await (source.lastDemand, source.detailRequests > 0) == (.all, true), true)
        }
        let gatedSource = TestMetricSource(gateSetDemand: true)
        try await withRecordingCoordinator(source: gatedSource, autoStart: false) { reentrant, _ in
            await reentrant.setPublicIPEnabled(true)
            await reentrant.start()
            await assertAsyncEqual(await gatedSource.fetchCount, 0)
            let enableDetails = Task { await reentrant.setDemand(.all) }
            await assertEventually { await (gatedSource.didEnterSetDemand, gatedSource.lastDemand) == (true, .all) }
            let disableDetails = Task { await reentrant.setDemand(.idle) }
            await assertEventually { await gatedSource.lastDemand == .idle }
            await gatedSource.releaseSetDemand()
            _ = await (enableDetails.value, disableDetails.value)
            try? await Task.sleep(for: .milliseconds(30))
            await assertAsyncEqual(await gatedSource.fetchCount, 0, "stale setDemand(.all) must not trigger public IP fetch after reentrant setDemand(.idle)")
            await reentrant.setDemand(.all)
            await assertEventually("a live setDemand(.all) with public IP enabled must still schedule fetch") { await gatedSource.fetchCount == 1 }
        }
    }

    func testStructuredDiskDataReachesTheSnapshot() async throws {
        let source = TestMetricSource(), totals = DiskByteTotals(read: 898_450_000_000, write: 1_534_000_000_000)
        await source.configureDisk(classes: ["/": .local, "/Volumes/share": .network],
                                   activity: ["/": VolumeActivity(readBytesPerSecond: 1_000, writeBytesPerSecond: 500)], totals: totals)
        try await withStartedCoordinator(source: source) { coordinator in
            await source.push()
            let snapshot = try await requireSnapshot(coordinator) { $0.diskByteTotals != nil }
            XCTAssertTrue(snapshot.volumeClasses["/"] == .local && snapshot.volumeClasses["/Volumes/share"] == .network
                          && snapshot.volumeActivity["/"]?.readBytesPerSecond == 1_000 && snapshot.diskByteTotals == totals)
        }
    }

    func testWrappedRingCacheZeroCopiesUnchangedSeriesAndSkipsRedundantStoreRegisters() async throws {
        try await withStartedCoordinator(maximumPoints: 4) { coordinator in
            let cpu = try builtin(), mem = try builtin(BuiltinMetrics.memoryUtilization), base = UITestSupport.referenceDate
            let cpuKey = SeriesKey(metric: cpu.identity), memKey = SeriesKey(metric: mem.identity)
            func points(for key: SeriesKey) async throws -> [ChartPoint] { try await unwrapAsync(await coordinator.currentSnapshot().series.first { $0.key == key }?.points) }
            for step in 0..<6 {
                let tick = base.addingTimeInterval(Double(step))
                try await ingest(coordinator, [(cpu, [:], tick, Double(step), 1), (mem, [:], tick, Double(step) * 10, 1)], now: tick)
            }
            await coordinator.flush()
            await assertAsyncEqual(await coordinator.storeRegisterCalls, 2, "source and resource must register once and stay cached")
            let memBefore = try await points(for: memKey), memAddress = memBefore.withUnsafeBufferPointer(\.baseAddress)
            XCTAssertEqual(memBefore.map(\.value), [20, 30, 40, 50])
            try await ingest(coordinator, cpu, 6, at: base.addingTimeInterval(6))
            await coordinator.flush()
            let (reg2, memAfter, cpuAfter) = try await (coordinator.storeRegisterCalls, points(for: memKey), points(for: cpuKey))
            XCTAssertTrue(reg2 == 2 && memAfter.map(\.value) == [20, 30, 40, 50]
                          && memAfter.withUnsafeBufferPointer(\.baseAddress) == memAddress && cpuAfter.map(\.value) == [3, 4, 5, 6])
            try await ingest(coordinator, mem, 60, at: base.addingTimeInterval(7))
            try await assertAsyncEqual(try await points(for: memKey).map(\.value), [30, 40, 50, 60])
        }
    }

    func testClearHistoryDropsTheRowsAndSaysWhetherItWorked() async throws {
        let cpu = try builtin(), cpuKey = SeriesKey(metric: cpu.identity)
        try await withRecordingCoordinator(autoStart: false) { coordinator, emitted in
            await assertAsyncEqual(await coordinator.clearHistory(), false, "a coordinator with no store has not cleared anything")
            await coordinator.start()
            try await ingest(coordinator, cpu, [(Date(), 0.4)])
            await coordinator.flush()
            XCTAssertFalse(try withHistoryStore { try $0.series(for: cpuKey, from: .distantPast, to: Date()).isEmpty })
            await assertAsyncEqual(await coordinator.clearHistory(), true, "the store deleted its rows")
            await assertAsyncEqual(await coordinator.currentSnapshot().series.allSatisfy(\.points.isEmpty), true)
            XCTAssertTrue(try withHistoryStore { try $0.series(for: cpuKey, from: .distantPast, to: Date()).isEmpty })
            await coordinator.store?.close()
            let beforeFailure = emitted.withLock(\.count)
            await assertAsyncEqual(await coordinator.clearHistory(), false)
            await assertStoreError(coordinator, isNil: false)
            let publishedAfterFailure = emitted.withLock { Array($0.dropFirst(beforeFailure)) }
            XCTAssertTrue(publishedAfterFailure.count == 1 && publishedAfterFailure.last?.storeError != nil)
        }
    }

    /// Health-only and listener-state-only transitions publish fresh snapshots both live and paused,
    /// and `stop()` clears `onListenerStateChange` for both direct and multiplexed receivers.
    func testHealthAndListenerStateChangesPublishFreshSnapshotsLiveAndPaused() async throws {
        let source = TestMetricSource(id: "otlp", kind: .otlp, tracksHealth: true, listenerState: .starting)
        try await withStartedCoordinator(source: source) { coordinator in
            let first = await coordinator.currentSnapshot()
            XCTAssertTrue(first.series.isEmpty && first.sourceHealth["otlp"]?.droppedBatches == 0 && first.otlpListener == .starting)
            source.recordDrop()
            let healthChanged = try await unwrapAsync(await coordinator.currentSnapshot(ifChangedSince: first.revision), "a health-only change is still a snapshot change")
            XCTAssertEqual([healthChanged.revision, UInt64(healthChanged.sourceHealth["otlp"]?.droppedBatches ?? -1)], [first.revision, 1])
            let failure = OTLPListenerState.failed(.addressInUse)
            source.setListenerState(failure)
            let stateChanged = try await unwrapAsync(await coordinator.currentSnapshot(ifChangedSince: first.revision), "a listener failure is a snapshot change")
            XCTAssertTrue(stateChanged.otlpListener == failure && stateChanged.revision == first.revision)
        }
        for multiplexed in [false, true] {
            let receiver = OTLPReceiver.ephemeralForTesting(), wrapped: any MetricSource = multiplexed ? MultiplexedSource(sources: [TestMetricSource(), receiver]) : receiver
            try await withRecordingCoordinator(source: wrapped, otlpReceiver: multiplexed ? receiver : nil, paused: true) { _, snapshots in
                XCTAssertNotNil(receiver.onListenerStateChange)
                await assertEventually("listener transition to .listening must publish a fresh snapshot immediately even while paused") {
                    guard let port = receiver.boundPort else { return false }
                    return snapshots.withLock { $0.contains { $0.otlpListener == .listening(port: port) } }
                }
            }
            XCTAssertNil(receiver.onListenerStateChange, "stop() must clear onListenerStateChange so no stale callback closure is retained")
        }
    }

    /// Partial details batches preserve prior structured fields, while explicit empty/nil clears them.
    func testStructuredDetailsPartialUpdateAndExplicitClear() async throws {
        let source = TestMetricSource(id: "detail", kind: .remote)
        try await withStartedCoordinator(source: source) { coordinator in
            let battery = BatteryStatus(percent: 64, state: .charging, watts: 18, minutesRemaining: 42), totals = DiskByteTotals(read: 1_000, write: 2_000)
            func pushAndWait(_ details: SourceDetails, where pred: (AppSnapshot) -> Bool) async throws -> AppSnapshot {
                await source.push(details)
                return try await requireSnapshot(coordinator, where: pred)
            }
            let first = try await pushAndWait(SourceDetails(volumeClasses: ["/": .local], volumeActivity: ["/": VolumeActivity(readBytesPerSecond: 10, writeBytesPerSecond: 20)], diskByteTotals: totals, battery: battery)) { $0.battery == battery }
            XCTAssertEqual(first.volumeClasses["/"], .local)
            let partial = try await pushAndWait(SourceDetails(volumeActivity: ["/": VolumeActivity(readBytesPerSecond: 30, writeBytesPerSecond: 40)])) { $0.volumeActivity["/"]?.readBytesPerSecond == 30 }
            XCTAssertTrue(partial.volumeClasses["/"] == .local && partial.volumeActivity["/"]?.readBytesPerSecond == 30 && partial.diskByteTotals == totals && partial.battery == battery)
            let cleared = try await pushAndWait(SourceDetails(volumeClasses: [:], battery: .some(nil))) { $0.volumeClasses.isEmpty }
            XCTAssertTrue(cleared.volumeClasses.isEmpty && cleared.battery == nil)
        }
    }

    func testExternalOTLPSeriesAreBoundedWhileLocalSeriesNeverEvict() async throws {
        let cap = 4, coordinator = makeCoordinator(maxExternal: cap, extStaleness: 60)
        let base = UITestSupport.referenceDate, localCPU = try builtin(), localKey = SeriesKey(metric: localCPU.identity)
        try await ingest(coordinator, localCPU, 25, at: base)
        for index in 0..<(cap + 5) {
            let tick = base.addingTimeInterval(Double(index + 1)), worker = ResourceID(rawValue: "worker-\(index)")
            try await ingest(coordinator, [
                (try customDescriptor("custom.job.rate.\(index)", resource: worker, unit: .one, semantics: .rate), [:], tick, Double(index), 2),
                (try customDescriptor("custom.job.bytes.\(index)", resource: worker, counter: true), [:], tick, Double(index * 100), nil),
            ], now: tick)
        }
        let (afterCap, counterCount) = await (coordinator.currentSnapshot(), coordinator.counterRates.count)
        XCTAssertTrue(afterCap.series.filter { $0.key.metric.source != "local" }.count <= cap && afterCap.series.contains { $0.key == localKey } && counterCount <= cap)
        try await ingest(coordinator, localCPU, 30, at: base.addingTimeInterval(120))
        let (finalKeys, counts) = await (coordinator.currentSnapshot().series.map(\.key),
                                         [coordinator.descriptors.count, coordinator.expectedIntervals.count, coordinator.displays.count, coordinator.counterRates.count])
        XCTAssertTrue(finalKeys == [localKey] && counts == [1, 1, 1, 0])
    }

    func testOTLPSeriesSharedResourcesAndMultiHostIsolation() async throws {
        try await withStartedCoordinator { coordinator in
            let now = Date(), descriptor = try customDescriptor("custom.requests", resource: "otlp-fixture")
            try await ingest(coordinator, descriptor, [(now, 42)], interval: nil)
            await coordinator.flush()
            try withHistoryStore { XCTAssertTrue(try $0.descriptor(for: descriptor.identity) != nil && $0.latest(for: SeriesKey(metric: descriptor.identity))?.point.value == 42) }
            let sharedResource: ResourceID = "shared-host", localDesc = try builtin(resource: sharedResource), otlpDesc = try customDescriptor("custom.tokens.rate", resource: sharedResource, semantics: .rate)
            try await ingest(coordinator, [(localDesc, [:], now, 0.35, nil), (otlpDesc, [:], now, 88, nil)])
            await coordinator.flush()
            await assertStoreError(coordinator)
            for (id, expected) in [(localDesc.identity, 0.35), (otlpDesc.identity, 88.0)] { XCTAssertEqual(try storeLatest(id) ?? -1, expected, accuracy: 0.0001) }

            let sharedName = MetricName(rawValue: "custom.shared"), sensorName = MetricName(rawValue: "custom.sensor")
            let hostASensor = try customDescriptor(sensorName.rawValue, resource: "host-a", unit: .celsius, semantics: .temperature)
            let hostBSensor = try customDescriptor(sensorName.rawValue, resource: "host-b", unit: .celsius, semantics: .temperature)
            try await ingest(coordinator, [
                (try customDescriptor(sharedName.rawValue, resource: "host-b", unit: .watt, semantics: .power), [:], now, 42, 1),
                (try customDescriptor(sharedName.rawValue, resource: "host-a", unit: .bytes, semantics: .memory), [:], now, 1_024, 1),
            ], now: now)
            await coordinator.ingest(SourceBatch(descriptors: [hostASensor, hostBSensor], samples: [try Sample(series: SeriesKey(metric: hostBSensor.identity), timestamp: now, value: .scalar(55))],
                                                 unavailable: [hostASensor.identity: .permissionDenied, MetricIdentity(source: "otlp", resource: "host-c", name: sensorName): .unsupported]), now: now)
            let (snapshot, history) = await (coordinator.currentSnapshot(), coordinator.history(for: [MetricRef(source: "otlp", resource: .all, name: sharedName)], window: .hour, now: now.addingTimeInterval(1)))
            XCTAssertEqual([snapshot.reading(for: U.otlpRef(sharedName, resource: "host-a")).primary?.display.format, snapshot.reading(for: U.otlpRef(sharedName, resource: "host-b")).primary?.display.format], [.bytes, .power])
            for (ref, expected, msg) in [
                (U.otlpRef(sensorName, resource: "host-a"), UnavailableReason.permissionDenied as UnavailableReason?, ""),
                (U.otlpRef(sensorName, resource: "host-b"), nil, "host-a unavailability must never leak onto host-b"),
                (U.otlpRef(sensorName, resource: "host-c"), .unsupported, ""),
                (MetricRef(source: "otlp", resource: .thisHost, name: sensorName), nil, "external OTLP unavailability must not leak onto thisHost"),
                (MetricRef(source: "otlp", resource: .all, name: sensorName), .permissionDenied, "wildcard resource lookup must pick deterministically by resource id"),
            ] { XCTAssertEqual(snapshot.unavailableReason(for: ref), expected, msg) }
            XCTAssertTrue(history.series.map(\.key.metric.resource) == ["host-a", "host-b"] && history.series.map(\.display.format) == [.bytes, .power])
        }
    }

    func testLocalEphemeralEvictionHonorsGracePeriodAndPauseResume() async throws {
        let base = UITestSupport.referenceDate, cpu = try builtin(), vol = try builtin(BuiltinMetrics.diskVolumeUtilization), net = try builtin(BuiltinMetrics.networkIO)
        let rootAttrs: MetricAttributes = ["mount": "/", "volume": "Macintosh HD"], usbAttrs: MetricAttributes = ["mount": "/Volumes/USB", "volume": "USB"]
        let rootKey = SeriesKey(metric: vol.identity, attributes: rootAttrs), usbKey = SeriesKey(metric: vol.identity, attributes: usbAttrs)

        let unmounted = makeCoordinator(localStaleness: 10)
        try await ingest(unmounted, [(cpu, [:], base, 0.2, nil), (vol, rootAttrs, base, 0.5, 2), (vol, usbAttrs, base, 0.3, 2)], now: base)
        await assertAsyncEqual(await seriesKeys(unmounted).contains(usbKey), true)
        let later = base.addingTimeInterval(15)
        try await ingest(unmounted, [(cpu, [:], later, 0.25, nil), (vol, rootAttrs, later, 0.51, 2)], now: later)
        let afterKeys = await seriesKeys(unmounted)
        XCTAssertTrue(!afterKeys.contains(usbKey) && afterKeys.contains(rootKey) && afterKeys.contains(SeriesKey(metric: cpu.identity)))

        let coordinator = makeCoordinator(localStaleness: 60), otlp = try customDescriptor("custom.otlp.heartbeat", source: "otlp", resource: "remote")
        let sensor = try customDescriptor("local.sensor.temp", source: "local", resource: "local", unit: .celsius, semantics: .temperature)
        let ifaceAttrs: MetricAttributes = ["interface": "en0", "direction": "receive"], sensorAttrs: MetricAttributes = ["sensor": "SOC0"]
        let ephemeralKeys = [usbKey, SeriesKey(metric: net.identity, attributes: ifaceAttrs), SeriesKey(metric: sensor.identity, attributes: sensorAttrs)]

        try await ingest(coordinator, [(vol, usbAttrs, base, 0.4, nil), (net, ifaceAttrs, base, 1_024, nil), (sensor, sensorAttrs, base, 48, nil)], now: base)
        await coordinator.setPaused(true, now: base.addingTimeInterval(1))
        let resumedAt = base.addingTimeInterval(180)
        for (resume, timestamp, value, present, label) in [
            (false, base.addingTimeInterval(120), 1.0, true, "paused local ephemeral series must not evict"),
            (true, resumedAt.addingTimeInterval(45), 2.0, true, "resumed series must survive refreshed grace window"),
            (false, resumedAt.addingTimeInterval(76), 3.0, false, "series should evict after full unrefreshed grace window"),
        ] {
            if resume { await coordinator.setPaused(false, now: resumedAt) }
            try await ingest(coordinator, otlp, value, at: timestamp)
            let keys = await seriesKeys(coordinator)
            for item in ephemeralKeys { XCTAssertEqual(keys.contains(item), present, "\(label): \(item)") }
        }
    }

    func testReadingRingRecoversFromBackwardClockJumpWhileToleratingSingleLatePacket() {
        let base = UITestSupport.referenceDate
        func point(_ offset: TimeInterval, _ value: Double) -> ChartPoint { ChartPoint(timestamp: base.addingTimeInterval(offset), value: value) }
        for (capacity, afterStray, afterForward, afterFirstBackward) in [
            (3, [1.0, 2, 3], [2.0, 3, 4], [2.0, 3, 4]), (10, [99.0, 1, 2, 3], [99.0, 1, 2, 3, 4], [10.0, 99, 1, 2, 3, 4]),
        ] {
            var ring = ReadingRing(capacity: capacity)
            for p in U.points([(100, 1), (101, 2), (102, 3)], from: base) { ring.append(p) }
            XCTAssertTrue(ring.count == 3 && ring.points.map(\.value) == [1, 2, 3])
            for (dt, v, expectedValues, latest, msg) in [
                (50.0, 99.0, afterStray, point(102, 3), ""), (103.0, 4.0, afterForward, point(103, 4), ""),
                (10.0, 10.0, afterFirstBackward, point(103, 4), "first backward sample waits for confirmation"),
                (11.0, 11.0, [10, 11], point(11, 11), ""), (12.0, 12.0, [10, 11, 12], point(12, 12), ""),
            ] {
                ring.append(point(dt, v))
                XCTAssertTrue(ring.points.map(\.value) == expectedValues && ring.latest == latest, msg)
            }
            XCTAssertEqual(ring.points, U.points([(10, 10), (11, 11), (12, 12)], from: base))
        }
    }

    func testStoreErrorSurfacesClearsAndStaysSeparateFromSourceStartFailure() async throws {
        try await withStartedCoordinator(source: TestMetricSource(id: "failing", kind: .remote, failStart: true)) { coordinator in
            await assertStoreError(coordinator)
            await assertAsyncNotNil(await coordinator.sourceStartError)
        }
        try await withStartedCoordinator { coordinator in
            let cpu = try builtin(), unregistered = try customDescriptor("custom.unregistered", resource: "transient-host"), unregisteredKey = SeriesKey(metric: unregistered.identity)
            func triggerWriteError(_ value: Double) async throws {
                await coordinator.ingest(SourceBatch(descriptors: [], samples: [try Sample(series: unregisteredKey, timestamp: Date(), value: .scalar(value))]))
                await coordinator.flush()
                await assertStoreError(coordinator, isNil: false)
            }
            try await triggerWriteError(1)
            try await ingest(coordinator, cpu, [(Date(), 0.45)])
            await coordinator.flush()
            await assertStoreError(coordinator)
            XCTAssertEqual(try storeLatest(cpu.identity), 0.45)
            try await triggerWriteError(2)
            await assertAsyncEqual(await coordinator.clearHistory(), true)
            await assertStoreError(coordinator)
            let clean = await coordinator.currentSnapshot()
            try FileManager.default.removeItem(at: directory)
            await assertAsyncEqual(await coordinator.clearHistory(), false)
            let afterMissingDir = try await unwrapAsync(await coordinator.currentSnapshot(ifChangedSince: clean.revision))
            XCTAssertNotNil(afterMissingDir.storeError)
        }
    }

    func testInFlightStartHandlesConcurrentStartAndStopCleanup() async throws {
        func startGated() async -> (TestMetricSource, AppCoordinator, OSAllocatedUnfairLock<[AppSnapshot]>, Task<Void, Never>) {
            let source = TestMetricSource(gateStart: true), snapshots = OSAllocatedUnfairLock<[AppSnapshot]>(initialState: [])
            let coordinator = makeCoordinator(source: source) { s in snapshots.withLock { $0.append(s) } }
            let startTask = Task { await coordinator.start() }
            await assertEventually { await source.isStartSuspended }
            return (source, coordinator, snapshots, startTask)
        }
        let (source, coordinator, snapshots, firstStart) = await startGated()
        await coordinator.start()
        await assertAsyncEqual(await (source.startCount, coordinator.task == nil) == (1, true), true)
        await source.resumeStart()
        await firstStart.value
        await assertAsyncEqual(await (source.startCount, coordinator.task != nil, coordinator.store != nil) == (1, true, true), true)
        let baseline = snapshots.withLock(\.count)
        XCTAssertEqual(baseline, 1)
        await source.push()
        await assertEventually { snapshots.withLock(\.count) >= baseline + 1 }
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(snapshots.withLock(\.count), baseline + 1)
        await coordinator.stop()
        let (stopSource, stopCoord, stopSnaps, stopStart) = await startGated()
        await stopCoord.stop()
        await stopSource.resumeStart()
        await stopStart.value
        let s = await (stopCoord.task != nil, stopCoord.store != nil, stopSource.stopCount, stopCoord.clearHistory())
        XCTAssertTrue(!s.0 && !s.1 && s.2 >= 2 && !s.3 && stopSnaps.withLock(\.count) == 0)
        await stopCoord.start()
        await assertAsyncEqual(await stopSource.startCount, 1)
    }

    func testPrunedResourceReconnectsAndSelfHealsUnknownResource() async throws {
        let shortPolicy = RetentionPolicy(rawWindow: 60, minuteWindow: 60, hourWindow: 60, rawToMinuteDelay: 0, minuteToHourDelay: 0), t0 = UITestSupport.referenceDate, t1 = t0.addingTimeInterval(300)
        func assertStore(resources: Int, latest id: MetricIdentity, value: Double) throws {
            try withHistoryStore { XCTAssertTrue(try $0.debugStats.resourceRowCount == resources && $0.latest(for: SeriesKey(metric: id))?.point.value == value) }
        }
        try await withStartedCoordinator(retention: shortPolicy) { coordinator in
            let localCPU = try builtin(), ephemeral = try customDescriptor("custom.worker.load", resource: "ephemeral-worker")
            try await ingest(coordinator, ephemeral, 1.0, at: t0, interval: nil)
            for step in 0..<59 { try await ingest(coordinator, localCPU, 0.25, at: t1.addingTimeInterval(Double(step))) }
            await assertStoreError(coordinator)
            try withHistoryStore { XCTAssertTrue(try $0.debugStats.resourceRowCount == 1 && $0.descriptor(for: ephemeral.identity) == nil) }
            try await ingest(coordinator, ephemeral, 42.0, at: t1.addingTimeInterval(60), interval: nil)
            await coordinator.flush()
            await assertStoreError(coordinator)
            try assertStore(resources: 2, latest: ephemeral.identity, value: 42.0)
        }
        directory = try U.tempDirectory(prefix: "stat3-coordinator-heal", in: self)
        try await withStartedCoordinator(retention: shortPolicy) { coordinator in
            let transient = try customDescriptor("custom.transient.tokens", resource: "transient-worker")
            try await ingest(coordinator, transient, 7.0, at: t0, interval: nil)
            await coordinator.flush()
            await assertAsyncEqual(await coordinator.storeRegisterCalls, 2)
            try await assertAsyncEqual(try await coordinator.store?.maintain(now: t1, policy: coordinator.historyPolicy).resourcesDeleted, 1)
            await assertAsyncEqual(await coordinator.storeRegisterCalls, 2)
            try await ingest(coordinator, transient, 99.0, at: t1, interval: nil)
            await coordinator.flush()
            await assertStoreError(coordinator)
            await assertAsyncEqual(await coordinator.storeRegisterCalls, 4)
            try assertStore(resources: 1, latest: transient.identity, value: 99.0)
        }
    }

    func testStoreMaintenanceThrottlesHighRateOTLPBurstsByBatchCountAndElapsedTime() async throws {
        let shortPolicy = RetentionPolicy(rawWindow: 60, minuteWindow: 60, hourWindow: 60, rawToMinuteDelay: 0, minuteToHourDelay: 0)
        let t0 = UITestSupport.referenceDate, otlp = try customDescriptor("custom.burst.events", resource: "burst-worker")
        try await withStartedCoordinator(maintenanceInterval: 60, retention: shortPolicy) { coordinator in
            for (count, start, step, expectedCalls) in [
                (59, 0.0, 0.001, 0),    // < 60 batches -> deferred
                (1, 0.059, 0.001, 1),   // 60th batch -> initial maintenance
                (180, 0.060, 0.001, 1), // high-rate OTLP burst in < 1s -> throttled
                (1, 60.059, 0.001, 2),  // >= 60s elapsed with >= 60 queued batches -> maintenance #2
                (10, 70.0, 12.0, 2),    // >= 60s elapsed but only 10 batches -> deferred
                (50, 185.0, 0.001, 3),  // 60th batch since #2 with >= 60s elapsed -> maintenance #3
                (60, 100.0, 0.5, 3),    // backward clock step clamps lastMaintenanceAt without bursting
                (1, 160.0, 0.001, 4),   // >= 60s after clamped backward timestamp -> maintenance #4
            ] {
                for index in 0..<count {
                    try await ingest(coordinator, otlp, Double(index), at: t0.addingTimeInterval(start + Double(index) * step), interval: nil)
                }
                await assertAsyncEqual(await coordinator.storeMaintenanceCalls, expectedCalls)
            }
            await assertStoreError(coordinator)
        }
        directory = try U.tempDirectory(prefix: "stat3-coordinator-maint-custom", in: self)
        try await withStartedCoordinator(maintenanceInterval: 10, retention: shortPolicy) { coordinator in
            for (count, start, expectedCalls) in [(60, 0.0, 1), (60, 5.0, 1), (1, 10.6, 2)] {
                for index in 0..<count { try await ingest(coordinator, otlp, Double(index), at: t0.addingTimeInterval(start + Double(index) * 0.01), interval: nil) }
                await assertAsyncEqual(await coordinator.storeMaintenanceCalls, expectedCalls)
            }
        }
    }

    func testHistoryHonorsPlainSeriesPreferenceAndRefAggregationLikeLiveReading() async throws {
        try await withStartedCoordinator { coordinator in
            let now = Date(), t0 = now.addingTimeInterval(-20), t1 = now.addingTimeInterval(-10), fan = try builtin(BuiltinMetrics.fanSpeed), cpu = try builtin()
            try await ingest(coordinator, [
                (fan, [:], t0, 1_200, 1), (fan, ["fan": "0"], t0, 1_200, 1), (fan, ["fan": "1"], t0, 1_800, 1),
                (cpu, ["cpu": "0"], t0, 0.2, 1), (cpu, ["cpu": "1"], t0, 0.4, 1), (cpu, ["cpu": "0"], t1, 0.4, 1), (cpu, ["cpu": "1"], t1, 0.8, 1),
            ], now: now)
            let snapshot = await coordinator.currentSnapshot(), unqualifiedFan = MetricRef.local(BuiltinMetrics.fanSpeed.name)
            let histFan = await coordinator.history(for: [unqualifiedFan], window: .hour, now: now)
            XCTAssertTrue(snapshot.reading(for: unqualifiedFan).series.count == 1 && histFan.series.count == 1 && (histFan.primary?.key.attributes.isEmpty ?? false) && histFan.primaryValue == 1_200)
            for (aggregation, expected) in [(Aggregation.average, [0.3, 0.6]), (.sum, [0.6, 1.2]), (.maximum, [0.4, 0.8]), (.minimum, [0.2, 0.4])] {
                let ref = MetricRef.local(BuiltinMetrics.cpuUtilization.name, aggregation: aggregation)
                let live = snapshot.reading(for: ref), hist = await coordinator.history(for: [ref], window: .hour, now: now)
                XCTAssertTrue(hist.series.count == 1 && hist.series[0].points.count == expected.count)
                for (index, value) in expected.enumerated() {
                    XCTAssertEqual(hist.series[0].points[index].value, value, accuracy: 1e-6)
                    XCTAssertEqual(live.series[0].points[index].value, value, accuracy: 1e-6)
                }
            }
        }
    }

    func testResolvedDisplayHonorsSourceDeclarationsIncludingLocalAIPreset() async throws {
        let preset = try LocalAIPreset.declaration()
        let customDecl = SourceDeclaration(source: "otlp", title: "Custom Rig", metrics: [
            DeclaredMetric(name: MetricName(rawValue: "rig.batch.latency"), title: "Batch Latency", unit: .second, semantics: .duration, format: DeclaredFormat(kind: .number, fractionDigits: 3)),
        ])
        _ = try LocalAIPreset.install(in: ConfigurationStore(directory: directory).declarationsDirectory)
        try await withStartedCoordinator { coordinator in
            let now = Date()
            try await ingest(coordinator, [
                (try customDescriptor("ai.requests.active", unit: .one, semantics: .count), [:], now, 3, nil),
                (try customDescriptor("ai.tokens.per.second", unit: MetricUnit("1/s"), semantics: .rate), [:], now, 42.5, nil),
                (try customDescriptor("rig.batch.latency", unit: .second, semantics: .duration), [:], now, 0.125, nil),
            ], now: now)
            let initial = await coordinator.currentSnapshot()
            for (metric, title, format) in [(MetricName("ai.requests.active"), DisplayText.localized("stat3.preset.local_ai.requests"), MetricFormat.number(fractionDigits: 0)),
                                            ("ai.tokens.per.second", .localized("stat3.preset.local_ai.tokens"), .number(fractionDigits: 1))] {
                let series = try XCTUnwrap(initial.reading(for: U.otlpRef(metric, resource: "host")).primary)
                XCTAssertTrue(series.display.title == title && series.display.format == format)
            }
            await coordinator.setDeclarations([preset, customDecl])
            let customRef = U.otlpRef("rig.batch.latency", resource: "host")
            let (livePrimary, histPrimary) = await (coordinator.currentSnapshot().reading(for: customRef).primary, coordinator.history(for: [customRef], window: .hour, now: now.addingTimeInterval(1)).primary)
            for display in [try XCTUnwrap(livePrimary).display, try XCTUnwrap(histPrimary).display] { XCTAssertTrue(display.title == .literal("Batch Latency") && display.format == .number(fractionDigits: 3)) }
        }
    }

    func testHistoryReportsEffectiveBucketCadenceForCompactedWindows() async throws {
        try await withStartedCoordinator { coordinator in
            let now = Date(), cpu = try builtin()
            let specs: [(MetricName, TimeInterval?)] = [("custom.slow.gauge", 120), ("custom.weekly.gauge", 7_200), ("custom.undeclared.gauge", nil)]
            try await ingest(coordinator, [(cpu, [:], now, 0.25, 2)] + specs.enumerated().map { (try customDescriptor($1.0.rawValue), [:], now, Double(($0 + 1) * 10), $1.1) }, now: now)
            let (slowRef, weeklyRef, undeclaredRef) = (U.otlpRef(specs[0].0, resource: "host"), U.otlpRef(specs[1].0, resource: "host"), U.otlpRef(specs[2].0, resource: "host"))
            for (window, ref, expected) in [
                (.minute, cpuRef, 2), (.fiveMinutes, cpuRef, 2), (.hour, cpuRef, 2), (.minute, slowRef, 120), (.fiveMinutes, slowRef, 120), (.hour, slowRef, 120),
                (.minute, undeclaredRef, nil), (.fiveMinutes, undeclaredRef, nil), (.hour, undeclaredRef, nil), (.day, cpuRef, 60), (.day, slowRef, 120), (.day, undeclaredRef, 60),
                (.week, cpuRef, 3_600), (.week, slowRef, 3_600), (.week, weeklyRef, 7_200), (.week, undeclaredRef, 3_600),
            ] as [(HistoryWindow, MetricRef, TimeInterval?)] {
                await assertAsyncEqual(await coordinator.history(for: [ref], window: window, now: now).primary?.expectedInterval, expected)
            }
        }
    }

    func testHistoryStitchesFinerTailAfterCompactedRollups() async throws {
        try await withStartedCoordinator { coordinator in
            let hour0: TimeInterval = 1_700_006_400, now = Date(timeIntervalSince1970: hour0 + 3 * 3_600 + 1_800), cpu = try builtin()
            try await ingest(coordinator, cpu, [
                (Date(timeIntervalSince1970: hour0 + 10), 0.10), (Date(timeIntervalSince1970: hour0 + 7_260), 0.30),
                (now.addingTimeInterval(-600), 0.50), (now.addingTimeInterval(-60), 0.70), (now.addingTimeInterval(-10), 0.90),
            ], interval: 2, now: now)
            await coordinator.flush()
            let result = try await coordinator.store?.maintain(now: now, policy: coordinator.historyPolicy)
            XCTAssertTrue((result?.minuteToHour ?? 0) > 0 && (result?.rawToMinute ?? 0) > 0)
            for (window, expectedInterval) in [(HistoryWindow.week, 3_600.0), (.day, 60.0)] {
                let series = try await unwrapAsync(await coordinator.history(for: [cpuRef], window: window, now: now).primary)
                XCTAssertTrue(series.points.map(\.value) == [0.10, 0.30, 0.50, 0.70, 0.90] && series.latest?.value == 0.90
                              && series.expectedInterval == expectedInterval && zip(series.points, series.points.dropFirst()).allSatisfy { $0.0.timestamp < $0.1.timestamp })
            }
        }
    }

    func testHistoryIncludesDiskOnlyAndEvictedSeriesOverDayAndWeekWindows() async throws {
        @MainActor func assertRendersAgedHistory(_ reading: ChartReading, window: HistoryWindow, expectedCount: Int) throws {
            XCTAssertEqual(reading.series.count, expectedCount)
            for series in reading.series {
                let last = try XCTUnwrap(series.points.last)
                XCTAssertTrue(series.freshness == .aged(lastSeen: last.timestamp) && series.freshness.isAvailable && series.isAvailable)
            }
            let card = U.historyCard(title: "History", series: reading.series, window: window, scaleMaximum: 1, honorsFreshness: true)
            XCTAssertTrue(!HistoryPanelView.withholds(card.reading, honorsFreshness: true) && HistoryPanelView.drawable(card.reading, honorsFreshness: true).count == expectedCount)
            card.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(U.inkCount(in: try XCTUnwrap(U.renderBitmap(card, appearance: nil)), viewWidth: card.bounds.width, rect: card.chartBounds), 0)
        }
        let now = Date(), cpu = try builtin()
        try await withStartedCoordinator { first in
            try await self.ingest(first, cpu, [(now.addingTimeInterval(-2 * 86_400), 0.25), (now.addingTimeInterval(-6 * 3_600), 0.65)], interval: 2, now: now)
            await first.flush()
            _ = try await first.store?.maintain(now: now, policy: first.historyPolicy)
        }
        try await withStartedCoordinator { reopened in
            await assertAsyncEqual(await reopened.currentSnapshot().series.isEmpty, true)
            for (window, expectedValues, expectedInterval) in [(HistoryWindow.day, [0.65], 60.0), (.week, [0.25, 0.65], 3_600.0)] {
                let reading = await reopened.history(for: [cpuRef], window: window, now: now), primary = try XCTUnwrap(reading.primary)
                XCTAssertTrue(primary.points.map(\.value) == expectedValues && primary.expectedInterval == expectedInterval && primary.display.format == BuiltinMetrics.cpuUtilization.display.format)
                try await MainActor.run { try assertRendersAgedHistory(reading, window: window, expectedCount: 1) }
            }
        }
        directory = try U.tempDirectory(prefix: "stat3-coordinator-evicted-hist", in: self)
        let decl = SourceDeclaration(source: "otlp", title: "Rig", metrics: [
            DeclaredMetric(name: "rig.tokens.rate", title: "Rig Tokens", unit: .one, semantics: .rate, format: DeclaredFormat(kind: .number, fractionDigits: 2)),
        ])
        try await withStartedCoordinator(extStaleness: 10, localStaleness: 10, declarations: [decl]) { coordinator in
            let vol = try builtin(BuiltinMetrics.diskVolumeUtilization), ext = try customDescriptor("rig.tokens.rate", resource: "worker-1", unit: .one, semantics: .rate)
            let usbAttrs: MetricAttributes = ["mount": "/Volumes/USB", "volume": "USB"], t0 = now.addingTimeInterval(-300), t1 = now.addingTimeInterval(-200)
            try await ingest(coordinator, [(vol, usbAttrs, t0, 0.45, 2), (ext, [:], t0, 12.5, nil)], now: t0)
            try await ingest(coordinator, cpu, 0.2, at: t1)
            let liveKeys = await seriesKeys(coordinator)
            XCTAssertFalse(liveKeys.contains(SeriesKey(metric: vol.identity, attributes: usbAttrs)) || liveKeys.contains(SeriesKey(metric: ext.identity)))
            let hist = await coordinator.history(for: [MetricRef.local(BuiltinMetrics.diskVolumeUtilization.name, attributes: ["mount": "/Volumes/USB"]), U.otlpRef("rig.tokens.rate", resource: "worker-1")], window: .day, now: now)
            XCTAssertTrue(hist.series.count == 2 && hist.series[0].points.map(\.value) == [0.45] && hist.series[1].points.map(\.value) == [12.5]
                          && hist.series[1].display.title == .literal("Rig Tokens") && hist.series[1].display.format == .number(fractionDigits: 2))
            try await MainActor.run { try assertRendersAgedHistory(hist, window: .day, expectedCount: 2) }
        }
    }

    func testRegisterAndWriteSkipsOrphanDescriptorsAndBackfillsCachedDescriptors() async throws {
        let shortPolicy = RetentionPolicy(rawWindow: 60, minuteWindow: 60, hourWindow: 60, rawToMinuteDelay: 0, minuteToHourDelay: 0)
        let t0 = UITestSupport.referenceDate, t1 = t0.addingTimeInterval(300)
        try await withStartedCoordinator(retention: shortPolicy) { coordinator in
            let cpu = try builtin(), power = try builtin(BuiltinMetrics.powerTotal), fan = try builtin(BuiltinMetrics.fanSpeed)
            let allDescriptors = [cpu, power, fan]
            for step in 0..<2 {
                let tick = t0.addingTimeInterval(Double(step))
                await coordinator.ingest(SourceBatch(
                    descriptors: allDescriptors,
                    samples: [try Sample(series: SeriesKey(metric: cpu.identity), timestamp: tick, value: .scalar(0.2 + Double(step) * 0.1))]
                ), now: tick)
            }
            await coordinator.flush()
            await assertStoreError(coordinator)
            await assertAsyncEqual(await coordinator.storeRegisterCalls, 2)
            try withHistoryStore { store in
                XCTAssertEqual(store.debugStats.metricRowCount, 1, "unsampled descriptors must not create orphan metric rows on later ticks")
                XCTAssertNil(try store.descriptor(for: power.identity))
                XCTAssertNil(try store.descriptor(for: fan.identity))
            }

            let deferred = try customDescriptor("custom.deferred.metric", resource: "deferred-worker"), deferredKey = SeriesKey(metric: deferred.identity)
            await coordinator.ingest(SourceBatch(descriptors: [deferred], samples: []), now: t0)
            await coordinator.ingest(SourceBatch(
                descriptors: [],
                samples: [try Sample(series: deferredKey, timestamp: t0, value: .scalar(12.5))]
            ), now: t0)
            await coordinator.flush()
            await assertStoreError(coordinator)
            XCTAssertEqual(try storeLatest(deferred.identity), 12.5)

            _ = try await coordinator.store?.maintain(now: t1, policy: shortPolicy)
            await coordinator.ingest(SourceBatch(
                descriptors: [],
                samples: [try Sample(series: deferredKey, timestamp: t1, value: .scalar(42.0))]
            ), now: t1)
            await coordinator.flush()
            await assertStoreError(coordinator)
            XCTAssertEqual(try storeLatest(deferred.identity), 42.0)
        }
    }

    func testWriteBufferingRespectsIntervalThresholdReadFreshnessAndLifecycleFlushes() async throws {
        XCTAssertEqual(AppCoordinator.defaultWriteFlushInterval, 120)
        XCTAssertEqual(AppCoordinator.defaultWriteFlushSampleThreshold, 10_000)
        XCTAssertEqual(AppCoordinator.defaultMaintenanceInterval, 600)

        let cpu = try builtin(), base = UITestSupport.referenceDate
        // 1. Interval and sample-count thresholds batch writes, backward clock clamps cleanly, and history() reads stay fresh without flushing.
        try await withStartedCoordinator(maintenanceInterval: 600, writeFlushInterval: 120, writeFlushSampleThreshold: 5) { coordinator in
            for (step, value) in [0.125, 0.25, 0.375].enumerated() {
                try await ingest(coordinator, cpu, value, at: base.addingTimeInterval(Double(step) * 30))
            }
            await assertAsyncEqual(await coordinator.storeFlushCalls, 0, "samples below flush interval and count threshold must stay buffered")
            await assertAsyncEqual(await coordinator.pendingWriteSampleCount, 3)
            XCTAssertNil(try storeLatest(cpu.identity), "buffered samples must not hit SQLite before flush")

            // History query merges pending buffer without triggering a SQLite commit.
            let unFlushedHistory = await coordinator.history(for: [cpuRef], window: .hour, now: base.addingTimeInterval(60))
            XCTAssertEqual(unFlushedHistory.primary?.points.map(\.value), [0.125, 0.25, 0.375])
            await assertAsyncEqual(await coordinator.storeFlushCalls, 0, "history() read must not force a disk flush")

            // Duplicate timestamp and out-of-order buffered point merge with last-write-wins ascending order.
            try await ingest(coordinator, cpu, [(base.addingTimeInterval(30), 0.3), (base.addingTimeInterval(15), 0.2)], now: base.addingTimeInterval(70))
            // 3 + 2 = 5 samples reaches writeFlushSampleThreshold -> flushes once.
            await assertAsyncEqual(await coordinator.storeFlushCalls, 1)
            await assertAsyncEqual(await coordinator.pendingWriteSampleCount, 0)
            XCTAssertEqual(try storeLatest(cpu.identity), 0.375)

            // Subsequent buffered point merges seamlessly on top of flushed disk points (including overwriting a disk timestamp).
            try await ingest(coordinator, cpu, [(base.addingTimeInterval(60), 0.4), (base.addingTimeInterval(90), 0.45)], now: base.addingTimeInterval(90))
            await assertAsyncEqual(await coordinator.storeFlushCalls, 1)
            let merged = await coordinator.history(for: [cpuRef], window: .hour, now: base.addingTimeInterval(90))
            XCTAssertEqual(merged.primary?.points.map(\.value), [0.125, 0.2, 0.3, 0.4, 0.45])
            await assertAsyncEqual(await coordinator.storeFlushCalls, 1)

            // Backward clock jump clamps oldestBufferedAt so elapsed flush triggers 120s after the clamped timestamp.
            try await ingest(coordinator, cpu, 0.5, at: base.addingTimeInterval(50))
            await assertAsyncEqual(await coordinator.storeFlushCalls, 1)
            try await ingest(coordinator, cpu, 0.6, at: base.addingTimeInterval(169))
            await assertAsyncEqual(await coordinator.storeFlushCalls, 1)
            try await ingest(coordinator, cpu, 0.7, at: base.addingTimeInterval(170))
            await assertAsyncEqual(await coordinator.storeFlushCalls, 2)
            XCTAssertEqual(try storeLatest(cpu.identity), 0.7)
        }

        // 2. Pause flushes buffered samples; clearHistory discards buffered samples; stop() flushes remaining samples.
        directory = try U.tempDirectory(prefix: "stat3-coordinator-lifecycle-flush", in: self)
        try await withStartedCoordinator(maintenanceInterval: 600, writeFlushInterval: 120, writeFlushSampleThreshold: 100) { coordinator in
            try await ingest(coordinator, cpu, 0.41, at: base)
            await assertAsyncEqual(await coordinator.storeFlushCalls, 0)
            await coordinator.setPaused(true, now: base.addingTimeInterval(1))
            await assertAsyncEqual(await coordinator.storeFlushCalls, 1)
            XCTAssertEqual(try storeLatest(cpu.identity), 0.41)

            await coordinator.setPaused(false, now: base.addingTimeInterval(2))
            try await ingest(coordinator, cpu, 0.88, at: base.addingTimeInterval(3))
            await assertAsyncEqual(await coordinator.pendingWriteSampleCount, 1)
            await assertAsyncEqual(await coordinator.clearHistory(), true)
            await assertAsyncEqual(await coordinator.pendingWriteSampleCount, 0)
            await coordinator.flush()
            XCTAssertNil(try storeLatest(cpu.identity), "clearHistory() must discard buffered samples so they never resurrect")

            try await ingest(coordinator, cpu, 0.92, at: base.addingTimeInterval(4))
            await assertAsyncEqual(await coordinator.pendingWriteSampleCount, 1)
            XCTAssertNil(try storeLatest(cpu.identity))
        }
        // withStartedCoordinator called stop() -> final buffered sample must be durably flushed to disk.
        XCTAssertEqual(try storeLatest(cpu.identity), 0.92)
    }

    /// Regression guardrail for the ~43.78 GB / 6-day (~85 KB/s) WAL write-amplification bug:
    /// exercises default `AppCoordinator` settings over a realistic steady-state 10-minute window
    /// (60 distinct series sampled every 2 s = 300 ticks = 18,000 samples) and enforces hard bounds
    /// on flush count, maintenance cadence, cumulative `-wal` bytes written, and post-maintenance truncation.
    func testSteadyStateTenMinuteWriteAmplificationStaysWithinBudget() async throws {
        let walPath = directory.appendingPathComponent("history.sqlite-wal").path
        func walBytes() -> Int64 {
            ((try? FileManager.default.attributesOfItem(atPath: walPath)[.size]) as? NSNumber)?.int64Value ?? 0
        }

        let coreDesc = try builtin(BuiltinMetrics.cpuCoreUtilization)
        let seriesCount = 60
        let seriesKeys = (0..<seriesCount).map { SeriesKey(metric: coreDesc.identity, attributes: ["cpu": "\($0)"]) }
        let expectedIntervals = Dictionary(uniqueKeysWithValues: seriesKeys.map { ($0, 2.0) })
        let base = UITestSupport.referenceDate

        func makeTickBatch(at timestamp: Date, seed: Int) throws -> SourceBatch {
            let samples = try seriesKeys.enumerated().map { idx, key in
                try Sample(series: key, timestamp: timestamp, value: .scalar(Double((seed + idx) % 100) / 100.0))
            }
            return SourceBatch(descriptors: [coreDesc], samples: samples, expectedIntervals: expectedIntervals)
        }

        let coordinator = AppCoordinator(directory: directory, source: TestMetricSource(), hostResource: "local", onSnapshot: { _ in })
        await coordinator.start()
        try await withStopped(coordinator) {
            // Seed >1 leaf page per series (~180 rows each) within the 1-hour window so every series occupies
            // its own distinct 4 KB B-tree leaf page (matching steady-state uptime > 1 h), plus 1 expired row
            // per series so the initial maintenance pass prunes and truncates `-wal` to 0 bytes.
            var seedSamples: [Sample] = []
            seedSamples.reserveCapacity(seriesCount * 181)
            let expiredTS = base.addingTimeInterval(-4_000)
            for (idx, key) in seriesKeys.enumerated() {
                seedSamples.append(try Sample(series: key, timestamp: expiredTS, value: .scalar(Double(idx) / 100.0)))
            }
            for step in 0..<180 {
                let ts = base.addingTimeInterval(-3_300 + Double(step) * 2)
                for (idx, key) in seriesKeys.enumerated() {
                    seedSamples.append(try Sample(series: key, timestamp: ts, value: .scalar(Double((step + idx) % 100) / 100.0)))
                }
            }
            let store = try await unwrapAsync(await coordinator.store)
            try store.register(source: "local", kind: SourceKind.local.rawValue)
            try store.register(resource: "local", source: "local")
            _ = try store.write(SampleBatch(descriptors: [coreDesc], samples: seedSamples, expectedIntervals: expectedIntervals))

            // Warm past initial maintenance (60 ticks at 2 s -> t = 120 s).
            for tick in 1...60 {
                let ts = base.addingTimeInterval(Double(tick) * 2)
                await coordinator.ingest(try makeTickBatch(at: ts, seed: tick), now: ts)
            }
            await assertAsyncEqual(await coordinator.storeMaintenanceCalls, 1, "initial maintenance should complete after warmup")
            XCTAssertEqual(walBytes(), 0, "warmup maintenance should truncate -wal to 0 before steady-state window")

            let flushesBefore = await coordinator.storeFlushCalls
            let maintBefore = await coordinator.storeMaintenanceCalls
            var lastFlushes = flushesBefore
            var lastWALBytes: Int64 = 0
            var observedFlushGrowths = 0

            // Steady-state 10-minute window: 300 ticks at 2 s (t = 122 s ... 720 s), 60 series = 18,000 samples.
            // Measure cumulative `-wal` bytes through tick 299 (t = 718 s), right before the 600 s maintenance pass.
            for tick in 1..<300 {
                let ts = base.addingTimeInterval(120 + Double(tick) * 2)
                await coordinator.ingest(try makeTickBatch(at: ts, seed: 60 + tick), now: ts)
                let flushesNow = await coordinator.storeFlushCalls
                let maintNow = await coordinator.storeMaintenanceCalls
                let currentWAL = walBytes()
                XCTAssertEqual(maintNow, maintBefore, "maintenance must not fire before 600 s (tick \(tick))")
                XCTAssertGreaterThanOrEqual(currentWAL, lastWALBytes, "WAL must grow monotonically without silent mid-window checkpoint resets")
                if flushesNow > lastFlushes {
                    XCTAssertGreaterThan(currentWAL, lastWALBytes, "each flush must append to WAL")
                    observedFlushGrowths += 1
                    lastFlushes = flushesNow
                }
                lastWALBytes = currentWAL
            }

            let preMaintainFlushes = await coordinator.storeFlushCalls - flushesBefore
            XCTAssertTrue(preMaintainFlushes >= 4 && preMaintainFlushes <= 5 && observedFlushGrowths == preMaintainFlushes,
                          "expected 4-5 batched flushes before 600 s maintenance, got \(preMaintainFlushes)")
            // Hard budget: <= 4 MiB cumulative `-wal` bytes before the 600 s maintenance pass
            // (measured ~2.3 MiB across 4 batched flushes ≈ ~4.8 KB/s ≈ ~2.5 GB / 6 days,
            // vs ~70+ MiB / 10 min ≈ ~120 KB/s under per-tick transactions).
            let maxPreMaintainWALBytes: Int64 = 4 * 1_024 * 1_024
            XCTAssertGreaterThan(lastWALBytes, 0)
            XCTAssertLessThanOrEqual(lastWALBytes, maxPreMaintainWALBytes,
                                     "steady-state 10-min WAL writes (\(lastWALBytes) B) exceeded \(maxPreMaintainWALBytes) B budget")

            // Tick 300 (t = 720 s): 600 s elapsed since warmup maintenance -> flushes final batch, prunes expired
            // warmup rows (t = -3300..-2942 < 720 - 3600 = -2880), and truncates `-wal` cleanly to 0 bytes.
            let endTS = base.addingTimeInterval(720)
            await coordinator.ingest(try makeTickBatch(at: endTS, seed: 360), now: endTS)
            let totalFlushes = await coordinator.storeFlushCalls - flushesBefore
            let totalMaint = await coordinator.storeMaintenanceCalls - maintBefore
            XCTAssertLessThanOrEqual(totalFlushes, 6, "10-minute window must batch into <= 6 flushes, never per-tick")
            XCTAssertEqual(totalMaint, 1, "10-minute window must trigger exactly 1 maintenance pass at 600 s")
            XCTAssertEqual(walBytes(), 0, "post-maintenance pruning pass must truncate -wal to 0 bytes")

            // Verify steady-state history remains intact and readable across the full 10-minute window.
            let sampleRef = MetricRef.local(BuiltinMetrics.cpuCoreUtilization.name, attributes: ["cpu": "0"])
            let reading = await coordinator.history(for: [sampleRef], window: .hour, now: endTS)
            let points = try XCTUnwrap(reading.primary?.points)
            XCTAssertEqual(points.count, 360, "expected 60 warmup + 300 steady-state points retained inside 1-hour window")
            XCTAssertEqual(points.first?.timestamp, base.addingTimeInterval(2))
            XCTAssertEqual(points.last?.timestamp, endTS)
        }
    }

    func testTransientSQLiteFailurePreservesAndCapsPendingWritesUntilRecovery() async throws {
        func execSQL(_ sql: String) throws {
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(directory.appendingPathComponent("history.sqlite").path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }

        let cpu = try builtin(), base = UITestSupport.referenceDate
        let coordinator = makeCoordinator(writeFlushInterval: 120, writeFlushSampleThreshold: 2, maximumPendingWriteSamples: 4)
        await coordinator.start()
        try await withStopped(coordinator) {
            try execSQL("CREATE TRIGGER fail_point_raw BEFORE INSERT ON point_raw BEGIN SELECT RAISE(ABORT, 'simulated transient io'); END;")

            for step in 0..<2 {
                try await ingest(coordinator, cpu, Double(step + 1) * 0.125, at: base.addingTimeInterval(Double(step)))
            }
            // Flush failed transiently: samples must stay preserved in pendingWrites and readable via history().
            await assertStoreError(coordinator, isNil: false)
            await assertAsyncEqual(await coordinator.storeFlushCalls, 0)
            await assertAsyncEqual(await coordinator.storeFlushAttempts, 1)
            await assertAsyncEqual(await coordinator.pendingWriteSampleCount, 2)
            let duringFailure = await coordinator.history(for: [cpuRef], window: .hour, now: base.addingTimeInterval(10))
            XCTAssertEqual(duringFailure.primary?.points.map(\.value), [0.125, 0.25])

            // Persistent failures cap retained samples and back off automatic retries (no 1 Hz retry storm).
            for step in 2..<7 {
                try await ingest(coordinator, cpu, Double(step + 1) * 0.125, at: base.addingTimeInterval(Double(step)))
            }
            await assertAsyncEqual(await coordinator.storeFlushAttempts, 1, "transient failure must back off instead of retrying every tick")
            await assertAsyncEqual(await coordinator.pendingWriteSampleCount, 4, "retained pending buffer must stay capped under persistent failure")
            XCTAssertNil(try storeLatest(cpu.identity))

            // Advancing past retry backoff (120s) retries once; backward clock clamps retry anchor cleanly.
            try await ingest(coordinator, cpu, 0.9, at: base.addingTimeInterval(121))
            await assertAsyncEqual(await coordinator.storeFlushAttempts, 2)
            try await ingest(coordinator, cpu, 0.91, at: base.addingTimeInterval(100))
            await assertAsyncEqual(await coordinator.storeFlushAttempts, 2)
            try await ingest(coordinator, cpu, 0.92, at: base.addingTimeInterval(219))
            await assertAsyncEqual(await coordinator.storeFlushAttempts, 2)
            try await ingest(coordinator, cpu, 0.93, at: base.addingTimeInterval(220))
            await assertAsyncEqual(await coordinator.storeFlushAttempts, 3)

            // Recovery: dropping the failing trigger lets an explicit flush() commit immediately even during backoff.
            try execSQL("DROP TRIGGER fail_point_raw;")
            let flushed = await coordinator.flush()
            XCTAssertTrue(flushed)
            await assertStoreError(coordinator)
            await assertAsyncEqual(await coordinator.storeFlushCalls, 1)
            await assertAsyncEqual(await coordinator.storeFlushAttempts, 4)
            await assertAsyncEqual(await coordinator.pendingWriteSampleCount, 0)
            let onDisk = try withHistoryStore { try $0.series(for: SeriesKey(metric: cpu.identity), from: .distantPast, to: .distantFuture) }
            XCTAssertEqual(onDisk.map(\.value), [0.91, 0.9, 0.92, 0.93])
        }
    }

    func testHistoryServesRecentRawWindowsFromMemoryAndFallsBackWhenNeeded() async throws {
        try await withStartedCoordinator(maximumPoints: 4, localStaleness: 10) { coordinator in
            let cpu = try builtin(), vol = try builtin(BuiltinMetrics.diskVolumeUtilization)
            let usbAttrs: MetricAttributes = ["mount": "/Volumes/USB", "volume": "USB"]
            let now = Date()

            // Ingest 3 points within the last minute: memory covers .minute, .fiveMinutes, and .hour with 0 SQLite queries.
            for step in 0..<3 {
                let ts = now.addingTimeInterval(Double(step - 2) * 2)
                try await ingest(coordinator, [(cpu, [:], ts, Double(step + 1) * 0.25, 2), (vol, usbAttrs, ts, 0.5, 2)], now: ts)
            }
            let minute = await coordinator.history(for: [cpuRef], window: .minute, now: now)
            let fiveMin = await coordinator.history(for: [cpuRef], window: .fiveMinutes, now: now)
            let hour = await coordinator.history(for: [cpuRef], window: .hour, now: now)
            XCTAssertEqual(minute.primary?.points.map(\.value), [0.25, 0.5, 0.75])
            XCTAssertEqual(fiveMin.primary?.points.map(\.value), [0.25, 0.5, 0.75])
            XCTAssertEqual(hour.primary?.points.map(\.value), [0.25, 0.5, 0.75])
            await assertAsyncEqual(await coordinator.storeHistoryQueryCount, 0, "complete in-memory rings must serve recent raw windows without querying SQLite")

            // Wrap ring past capacity (4) so oldest point is newer than `start`: .hour must fall back to SQLite to recover earlier points.
            for step in 3..<6 {
                let ts = now.addingTimeInterval(Double(step) * 2)
                try await ingest(coordinator, cpu, Double(step + 1) * 0.1, at: ts, interval: 2, now: ts)
            }
            let wrappedNow = now.addingTimeInterval(10)
            let wrappedHour = await coordinator.history(for: [cpuRef], window: .hour, now: wrappedNow)
            XCTAssertEqual(wrappedHour.primary?.points.count, 6, "wrapped ring must fall back to SQLite + pendingWrites to include pre-ring points")
            await assertAsyncEqual(await coordinator.storeHistoryQueryCount, 1)

            // Evicted local ephemeral series falls back to SQLite so disk-only history is never lost.
            let later = now.addingTimeInterval(35)
            try await ingest(coordinator, cpu, 0.9, at: later, interval: 2, now: later)
            let evictedVol = await coordinator.history(for: [.local(BuiltinMetrics.diskVolumeUtilization.name, attributes: ["mount": "/Volumes/USB"])], window: .minute, now: later)
            XCTAssertEqual(evictedVol.primary?.points.count, 3)
            await assertAsyncEqual(await coordinator.storeHistoryQueryCount, 2)
        }

        // Same-count backward clock reset (capacity=2: [t-100, t] -> backward pair [t-120, t-110]) and failed seedHistory() both force SQLite fallback.
        directory = try U.tempDirectory(prefix: "stat3-coordinator-seed-backward", in: self)
        try await withStartedCoordinator(maximumPoints: 2) { coordinator in
            let cpu = try builtin(), now = Date()
            try await ingest(coordinator, cpu, 0.25, at: now.addingTimeInterval(-100), interval: 2, now: now.addingTimeInterval(-100))
            try await ingest(coordinator, cpu, 0.5, at: now, interval: 2, now: now)
            _ = await coordinator.history(for: [cpuRef], window: .minute, now: now)
            await assertAsyncEqual(await coordinator.storeHistoryQueryCount, 0)

            // Confirmed backward clock step keeps ring.count == 2 while replacing latest with earlier timestamp,
            // and even with ring.first (t-120) <= start (t-115), backwardResetAt must force SQLite fallback.
            try await ingest(coordinator, cpu, 0.75, at: now.addingTimeInterval(-120), interval: 2, now: now.addingTimeInterval(-120))
            try await ingest(coordinator, cpu, 0.875, at: now.addingTimeInterval(-110), interval: 2, now: now.addingTimeInterval(-110))
            _ = await coordinator.history(for: [cpuRef], window: .minute, now: now.addingTimeInterval(-55))
            await assertAsyncEqual(await coordinator.storeHistoryQueryCount, 1, "same-count backward ring reset must fall back to SQLite")

            // Failed seedHistory() leaves seededSince nil so subsequent history() queries do not trust incomplete memory.
            await coordinator.store?.close()
            await coordinator.seedHistory()
            await assertAsyncNil(await coordinator.seededSince, "failed seedHistory() must leave seededSince nil")
        }
    }

    func testOTLPFloodEnforcesMinimumAutoFlushIntervalAndDropsOverflowSeriesBeforeSQLite() async throws {
        let base = UITestSupport.referenceDate, otlp = try customDescriptor("custom.flood.rate", resource: "flood-worker")

        // 1. Runaway OTLP stream hitting writeFlushSampleThreshold every second never flushes faster than the 30 s minimum interval.
        try await withStartedCoordinator(maintenanceInterval: 600, writeFlushInterval: 120, writeFlushSampleThreshold: 10) { coordinator in
            func makeTenSamples(at second: TimeInterval) throws -> [(MetricDescriptor, MetricAttributes, Date, Double, TimeInterval?)] {
                (0..<10).map { offset in (otlp, [:], base.addingTimeInterval(second + Double(offset) * 0.01), Double(offset), 1) }
            }
            try await ingest(coordinator, try makeTenSamples(at: 0), now: base)
            await assertAsyncEqual(await coordinator.storeFlushCalls, 1, "initial threshold hit flushes once")

            for second in 1..<30 {
                try await ingest(coordinator, try makeTenSamples(at: Double(second)), now: base.addingTimeInterval(Double(second)))
            }
            await assertAsyncEqual(await coordinator.storeFlushCalls, 1, "automatic flushes must not repeat within 30 s minimum interval")
            await assertAsyncEqual(await coordinator.pendingWriteSampleCount, 290)

            // Once 30 s have elapsed, the next batch flushes automatically.
            try await ingest(coordinator, otlp, 99, at: base.addingTimeInterval(30), now: base.addingTimeInterval(30))
            await assertAsyncEqual(await coordinator.storeFlushCalls, 2)
            await assertAsyncEqual(await coordinator.pendingWriteSampleCount, 0)

            // Explicit flush() still commits immediately even inside the 30 s cooldown.
            try await ingest(coordinator, otlp, 100, at: base.addingTimeInterval(31), now: base.addingTimeInterval(31))
            await assertAsyncEqual(await coordinator.storeFlushCalls, 2)
            await assertAsyncEqual(await coordinator.flush(), true)
            await assertAsyncEqual(await coordinator.storeFlushCalls, 3)
        }

        // 2. High-cardinality OTLP spam beyond maximumExternalSeries is dropped before reaching WriteFlushCoordinator or SQLite.
        directory = try U.tempDirectory(prefix: "stat3-coordinator-cardinality", in: self)
        let cap = 4
        let bounded = makeCoordinator(maxExternal: cap, writeFlushInterval: 120, writeFlushSampleThreshold: 100)
        await bounded.start()
        try await withStopped(bounded) {
            let localCPU = try builtin(), localKey = SeriesKey(metric: localCPU.identity)
            let externalItems = try (0..<10).map { idx -> (MetricDescriptor, MetricAttributes, Date, Double, TimeInterval?) in
                (try customDescriptor("custom.spam.\(idx)", resource: ResourceID(rawValue: "spam-\(idx)")), [:], base, Double(idx), 1)
            }
            try await ingest(bounded, [(localCPU, [:], base, 0.5, 1)] + externalItems, now: base)
            let admittedExternal = await Set(bounded.currentSnapshot().series.map(\.key).filter { $0.metric.source != "local" })
            XCTAssertEqual(admittedExternal.count, cap)
            await assertAsyncEqual(await bounded.pendingWriteSampleCount, 1 + cap, "overflow external series must be dropped before buffering for SQLite")

            await bounded.flush()
            try withHistoryStore { store in
                let storedKeys = Set(try store.activeSeries(since: .distantPast).map(\.key))
                XCTAssertEqual(storedKeys, admittedExternal.union([localKey]))
                for (descriptor, _, _, _, _) in externalItems where !admittedExternal.contains(SeriesKey(metric: descriptor.identity)) {
                    XCTAssertNil(try store.latest(for: SeriesKey(metric: descriptor.identity)))
                    XCTAssertNil(try store.descriptor(for: descriptor.identity))
                }
            }
        }

        // 3. Multi-batch advancing-timestamp cardinality spam cannot evict live external series or leak overflow into SQLite.
        directory = try U.tempDirectory(prefix: "stat3-coordinator-multibatch-cardinality", in: self)
        let multiBatch = makeCoordinator(maxExternal: cap, extStaleness: 60, writeFlushInterval: 120, writeFlushSampleThreshold: 100)
        await multiBatch.start()
        try await withStopped(multiBatch) {
            var allDescriptors: [MetricDescriptor] = []
            for idx in 0..<20 {
                let tick = base.addingTimeInterval(Double(idx))
                let desc = try customDescriptor("custom.stream.\(idx)", resource: ResourceID(rawValue: "stream-\(idx)"))
                allDescriptors.append(desc)
                try await ingest(multiBatch, desc, Double(idx), at: tick, now: tick)
            }
            let expectedAdmitted = Set(allDescriptors.prefix(cap).map { SeriesKey(metric: $0.identity) })
            await assertAsyncEqual(await Set(multiBatch.currentSnapshot().series.map(\.key)), expectedAdmitted)
            await assertAsyncEqual(await multiBatch.pendingWriteSampleCount, cap, "advancing-timestamp overflow batches must not enter pending write buffer")

            // Updates to an already-admitted external series still persist normally.
            try await ingest(multiBatch, allDescriptors[0], 42.5, at: base.addingTimeInterval(25), now: base.addingTimeInterval(25))
            await multiBatch.flush()
            try withHistoryStore { store in
                let storedKeys = Set(try store.activeSeries(since: .distantPast).map(\.key))
                XCTAssertEqual(storedKeys, expectedAdmitted)
                XCTAssertEqual(try store.latest(for: SeriesKey(metric: allDescriptors[0].identity))?.point.value, 42.5)
                for overflow in allDescriptors.dropFirst(cap) {
                    XCTAssertNil(try store.latest(for: SeriesKey(metric: overflow.identity)))
                    XCTAssertNil(try store.descriptor(for: overflow.identity))
                }
            }

            // Once stale (> 60 s), brand-new external series are admitted again after pruning stale entries.
            let freshAfterStale = try customDescriptor("custom.stream.recovered", resource: "stream-recovered")
            let later = base.addingTimeInterval(100)
            try await ingest(multiBatch, freshAfterStale, 77.0, at: later, now: later)
            await multiBatch.flush()
            XCTAssertEqual(try storeLatest(freshAfterStale.identity), 77.0)
        }

        // 4. OTLP flood exceeding maximumPendingWriteSamples during 30 s cooldown drops oldest external samples first and preserves buffered local samples.
        directory = try U.tempDirectory(prefix: "stat3-coordinator-trim-local-priority", in: self)
        let trimCoord = makeCoordinator(writeFlushInterval: 120, writeFlushSampleThreshold: 5, maximumPendingWriteSamples: 12)
        await trimCoord.start()
        try await withStopped(trimCoord) {
            let localCPU = try builtin(), localKey = SeriesKey(metric: localCPU.identity)
            // Trigger initial flush at t = 0 to enter 30 s cooldown.
            let initial = (0..<5).map { idx in (otlp, MetricAttributes.empty, base.addingTimeInterval(Double(idx) * 0.01), Double(idx), 1.0 as TimeInterval?) }
            try await ingest(trimCoord, initial, now: base)
            await assertAsyncEqual(await trimCoord.storeFlushCalls, 1)

            // Buffer 4 local CPU readings at t = 1..4, then flood 30 OTLP samples at t = 5..10 (> cap 12) during cooldown.
            for step in 1...4 {
                let ts = base.addingTimeInterval(Double(step))
                try await ingest(trimCoord, localCPU, Double(step) * 0.125, at: ts, now: ts)
            }
            for step in 0..<30 {
                let ts = base.addingTimeInterval(5 + Double(step) * 0.1)
                try await ingest(trimCoord, otlp, Double(100 + step), at: ts, now: ts)
            }
            await assertAsyncEqual(await trimCoord.storeFlushCalls, 1, "flood within 30 s must stay in cooldown")
            await assertAsyncEqual(await trimCoord.pendingWriteSampleCount, 12)

            await trimCoord.flush()
            let localPoints = try withHistoryStore { try $0.series(for: localKey, from: .distantPast, to: .distantFuture) }
            XCTAssertEqual(localPoints.map(\.value), [0.125, 0.25, 0.375, 0.5], "buffered local samples must survive OTLP pending-buffer overflow trimming")
            let otlpPoints = try withHistoryStore { try $0.series(for: SeriesKey(metric: otlp.identity), from: base.addingTimeInterval(5), to: .distantFuture) }
            XCTAssertEqual(otlpPoints.map(\.value), (22..<30).map { Double(100 + $0) }, "newest external samples should fill remaining buffer capacity")
        }
    }
}
