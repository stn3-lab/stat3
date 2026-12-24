import os
import XCTest
import Stat3Model
@testable import Stat3Sources

final class LocalSystemSourceTests: XCTestCase {
    private typealias M = BuiltinMetrics
    private static let resource: ResourceID = "host-1"
    private static let sharedSampler = OSAllocatedUnfairLock<SystemSampler?>(uncheckedState: nil)

    private func withSharedSampler<T>(_ body: (SystemSampler) -> T) -> T {
        Self.sharedSampler.withLockUnchecked { sampler in
            if let existing = sampler { return body(existing) }
            let instance = SystemSampler(resource: Self.resource, interval: 1)
            _ = instance.sample(now: Date().addingTimeInterval(-1))
            sampler = instance
            return body(instance)
        }
    }
    private func samples(in batch: SourceBatch, named metric: BuiltinMetric) -> [Sample] { batch.samples.filter { $0.series.metric.name == metric.name } }
    private func localIdentity(_ metric: BuiltinMetric) throws -> MetricIdentity { try metric.descriptor(source: "local", resource: Self.resource).identity }
    private func sampleWithCPU() -> SourceBatch {
        withSharedSampler { sampler in
            let deadline = Date().addingTimeInterval(0.5)
            var now = Date(), batch = sampler.sample(now: now)
            while samples(in: batch, named: BuiltinMetrics.cpuUtilization).isEmpty
                    || samples(in: batch, named: BuiltinMetrics.diskIO).isEmpty, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
                now = now.addingTimeInterval(0.5)
                batch = sampler.sample(now: now)
            }
            return batch
        }
    }
    private func waitUntil(_ message: String = "condition timed out", file: StaticString = #filePath, line: UInt = #line, predicate: () async -> Bool) async { await OTLPTestSupport.waitUntil(timeout: 1.0, message, file: file, line: line, predicate: predicate) }
    @discardableResult
    private func nextBatch(from iterator: inout AsyncStream<SourceBatch>.AsyncIterator, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) async throws -> SourceBatch {
        let batch = await iterator.next()
        return try XCTUnwrap(batch, message, file: file, line: line)
    }
    private func withRunningSource(_ source: LocalSystemSource, demand: CollectionDemand? = nil, paused: Bool = false, _ body: (inout AsyncStream<SourceBatch>.AsyncIterator) async throws -> Void) async throws {
        if let demand { await source.setDemand(demand) }
        if paused { await source.setPaused(true) }
        try await source.start()
        var iterator = source.batches.makeAsyncIterator()
        var failure: Error?
        do { try await body(&iterator) } catch { failure = error }
        await source.stop()
        while await iterator.next() != nil {}
        if let failure { throw failure }
    }
    private func assertStreamFinished(_ source: LocalSystemSource, file: StaticString = #filePath, line: UInt = #line) async {
        var iter = source.batches.makeAsyncIterator()
        await assertAsync(true, await iter.next() == nil, file: file, line: line)
    }
    private func assertAsync<T: Equatable & Sendable>(_ expected: T, _ read: @autoclosure () async -> T, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) async {
        let actual = await read()
        XCTAssertEqual(actual, expected, message, file: file, line: line)
    }
    private func waitPaused(_ source: LocalSystemSource, _ expected: Bool = true, file: StaticString = #filePath, line: UInt = #line) async { await waitUntil(file: file, line: line) { await source.isSuspendedInPauseGate == expected } }
    @discardableResult
    private func pauseAndResumeOnce(_ source: LocalSystemSource, clock: GatedLoopClock, iterator: inout AsyncStream<SourceBatch>.AsyncIterator, file: StaticString = #filePath, line: UInt = #line) async throws -> SourceBatch {
        await waitUntil(file: file, line: line) { await clock.isWaiting }
        await source.setPaused(true)
        await waitPaused(source, file: file, line: line)
        await source.setPaused(false)
        return try await nextBatch(from: &iterator, file: file, line: line)
    }
    private func withClockedSource<C: TestLoopClock>(_ clock: C, interval: TimeInterval, demand: CollectionDemand? = nil, paused: Bool = false, processSampler: ProcessSampler? = nil, networkDetailsSampler: NetworkDetailsSampler? = nil, _ body: (LocalSystemSource, inout AsyncStream<SourceBatch>.AsyncIterator) async throws -> Void) async throws {
        let (source, _) = makeTrackedSource(interval: interval, processSampler: processSampler, networkDetailsSampler: networkDetailsSampler, loopClock: clock.loopClock)
        try await withRunningSource(source, demand: demand, paused: paused) { try await body(source, &$0) }
    }
    private func withSpySource(interval: TimeInterval = 10, demand: CollectionDemand, networkDetailsSampler: NetworkDetailsSampler? = nil, _ body: (LocalSystemSource, SpyLoopClock, SourceBatch, inout AsyncStream<SourceBatch>.AsyncIterator) async throws -> Void) async throws {
        let spy = SpyLoopClock()
        try await withClockedSource(spy, interval: interval, demand: demand, networkDetailsSampler: networkDetailsSampler) { source, iterator in
            let first = try await nextBatch(from: &iterator)
            await waitUntil { spy.sleepCallCount == 1 }
            try await body(source, spy, first, &iterator)
        }
    }
    private func assertNoWake(_ spy: SpyLoopClock, expectedSleeps: Int, after action: () async -> Void, file: StaticString = #filePath, line: UInt = #line) async throws {
        await action()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(spy.sleepCallCount, expectedSleeps, file: file, line: line)
    }
    @discardableResult
    private func assertImmediateWake(_ spy: SpyLoopClock, expectedSleeps: Int, iterator: inout AsyncStream<SourceBatch>.AsyncIterator, file: StaticString = #filePath, line: UInt = #line, after action: () async -> Void) async throws -> SourceBatch {
        let start = ContinuousClock.now
        await action()
        let batch = try await nextBatch(from: &iterator, file: file, line: line)
        XCTAssertLessThan(start.duration(to: ContinuousClock.now), .seconds(2), file: file, line: line)
        await waitUntil(file: file, line: line) { spy.sleepCallCount == expectedSleeps }
        return batch
    }
    private func makeTrackedSource(interval: TimeInterval = 0.1, processSampler: ProcessSampler? = nil, networkDetailsSampler: NetworkDetailsSampler? = nil, loopClock: LocalSystemSource.LoopClock = .live, lowPowerModeProvider: @escaping @Sendable () -> Bool = { false }) -> (source: LocalSystemSource, createdCount: () -> Int) {
        let created = OSAllocatedUnfairLock(initialState: 0), resource = Self.resource
        let source = LocalSystemSource(resource: resource, interval: interval, processSampler: processSampler, networkDetailsSampler: networkDetailsSampler, loopClock: loopClock, lowPowerModeProvider: lowPowerModeProvider) {
            created.withLock { $0 += 1 }
            return SystemSampler(resource: resource, interval: interval)
        }
        return (source, { created.withLock { $0 } })
    }

    func testProbeTheLocalSamplerReadsTheMachineAndSensors() throws {
        let coldBatch = SystemSampler(resource: Self.resource).sample()
        XCTAssertTrue(coldBatch.unavailable[try localIdentity(BuiltinMetrics.cpuUtilization)] == .noData && samples(in: coldBatch, named: BuiltinMetrics.cpuUtilization).isEmpty)
        let batch = sampleWithCPU()
        XCTAssertFalse(batch.samples.isEmpty)
        for required in [M.cpuUtilization, M.memoryUtilization, M.uptime, M.diskIO, M.networkIO, M.diskVolumeUsed] {
            XCTAssertFalse(samples(in: batch, named: required).isEmpty, "missing sample for \(required.name.rawValue)")
        }
        for sample in batch.samples {
            guard case .scalar(let value) = sample.value else { return XCTFail("the local sampler only emits scalars") }
            XCTAssertTrue(value.isFinite)
            if sample.series.metric.name != BuiltinMetrics.batteryPower.name { XCTAssertGreaterThanOrEqual(value, 0) }
        }
        XCTAssertEqual([batch.descriptors.count, batch.expectedIntervals.count], [41, batch.samples.count])
        for metric in [M.gpuUtilization, M.networkInterfaceIO] { XCTAssertTrue(batch.descriptors.contains { $0.identity.name == metric.name }) }
        let perInterface = samples(in: batch, named: BuiltinMetrics.networkInterfaceIO)
        XCTAssertTrue(!perInterface.isEmpty && perInterface.allSatisfy { $0.series.attributes["interface"] != nil && ["receive", "transmit"].contains($0.series.attributes["direction"] ?? "") })
        let cores = samples(in: batch, named: BuiltinMetrics.cpuCoreUtilization)
        XCTAssertTrue(!cores.isEmpty && cores.allSatisfy { $0.series.attributes["cpu"] != nil && ($0.series.attributes["cluster"].map { ["E", "P"].contains($0) } ?? true) })
        func scalar(_ sample: Sample) -> Double? { if case .scalar(let value) = sample.value { value } else { nil } }
        if cores.contains(where: { $0.series.attributes["cluster"] == "P" }) {
            for (cluster, metric) in [("P", M.cpuPerformanceUtilization), ("E", M.cpuEfficiencyUtilization)] {
                let clusterSamples = samples(in: batch, named: metric), members = cores.filter { $0.series.attributes["cluster"] == cluster }.compactMap(scalar)
                XCTAssertEqual(clusterSamples.count, 1)
                XCTAssertEqual(clusterSamples.compactMap(scalar).first ?? -1, members.reduce(0, +) / Double(members.count), accuracy: 1e-12)
            }
        }
        let sensors = samples(in: batch, named: BuiltinMetrics.temperature)
        guard !sensors.isEmpty else { throw XCTSkip("this machine exposes no SMC temperature sensors") }
        XCTAssertTrue(sensors.allSatisfy { $0.series.attributes["sensor"] != nil }, "a sensor row needs its key")
        if let table = SensorNameTable.entries(forModel: Sysctl.modelIdentifier()) {
            XCTAssertTrue(Set(sensors.compactMap { $0.series.attributes["sensor"] }).isSubset(of: Set(table.map(\.key))))
        }
        let clusters = samples(in: batch, named: BuiltinMetrics.cpuFrequency).compactMap { $0.series.attributes["cluster"] }
        guard !clusters.isEmpty else { throw XCTSkip("IOReport frequencies are unavailable on this machine") }
        XCTAssertEqual(Set(clusters), ["E", "P"])
    }

    func testUptimeIsWallClockTimeSinceBoot() throws {
        let boot = try XCTUnwrap(SystemSampler.bootTime())
        XCTAssertLessThan(boot, Date(), "the machine booted in the past")
        let batch = withSharedSampler { $0.sample() }
        guard case .scalar(let value) = try XCTUnwrap(samples(in: batch, named: BuiltinMetrics.uptime).first).value else { return XCTFail("uptime is a scalar") }
        XCTAssertEqual(value, Date().timeIntervalSince(boot), accuracy: 5)
        let clampedBatch = withSharedSampler { $0.sample(now: Date(timeIntervalSince1970: 0), includeSlow: false) }
        XCTAssertEqual(try XCTUnwrap(samples(in: clampedBatch, named: BuiltinMetrics.uptime).first).value, .scalar(0))
    }

    func testProbeTheSamplerKeysEveryFanSeries() throws {
        let batch = withSharedSampler { $0.sample() }
        let speeds = samples(in: batch, named: BuiltinMetrics.fanSpeed)
        guard !speeds.isEmpty else { throw XCTSkip("this machine reports no fans") }
        let perFan = speeds.filter { !$0.series.attributes.isEmpty }, indices = perFan.compactMap { $0.series.attributes["fan"] }
        let shares = samples(in: batch, named: BuiltinMetrics.fanUtilization)
        XCTAssertEqual(speeds.filter { $0.series.attributes.isEmpty }.count, 1, "the first fan keeps the unqualified series")
        XCTAssertFalse(perFan.isEmpty)
        XCTAssertEqual([indices.count, Set(indices).count, shares.filter { !$0.series.attributes.isEmpty }.count], [perFan.count, perFan.count, perFan.count])
        XCTAssertLessThanOrEqual(shares.filter { $0.series.attributes.isEmpty }.count, 1)
    }

    func testTurningFrequencyMonitoringOffMarksItNotMonitored() throws {
        let (off, on) = withSharedSampler { ($0.sample(monitorsFrequency: false), $0.sample()) }
        for metric in [BuiltinMetrics.cpuFrequency, BuiltinMetrics.gpuFrequency] {
            let identity = try localIdentity(metric)
            XCTAssertEqual(off.unavailable[identity], .notMonitored)
            XCTAssertTrue(samples(in: off, named: metric).isEmpty)
            XCTAssertNotEqual(on.unavailable[identity], .notMonitored)
        }
    }

    func testNetworkDetailsComeFromTheSystemWithoutPrivileges() throws {
        let path = NSTemporaryDirectory() + "stat3-preferences-\(UUID().uuidString).plist"
        let plist: [String: Any] = ["CurrentSet": "/Sets/ABC-123", "Sets": ["ABC-123": ["UserDefinedName": "Automatic"]]]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        XCTAssertEqual(NetworkDetailsSampler.readLocation(at: path), "Automatic")
        XCTAssertNil(NetworkDetailsSampler.readLocation(at: path + ".missing"))

        let details = NetworkDetailsSampler().sample()
        guard !details.interfaces.isEmpty else { throw XCTSkip("this machine exposes no en*/pdp_ip* interfaces") }
        for interface in details.interfaces {
            XCTAssertTrue(!interface.name.isEmpty && NetworkDetailsSampler.lists(name: interface.name))
            XCTAssertTrue(interface.addresses.allSatisfy { !["fe80:", "169.254."].contains(where: $0.text.lowercased().hasPrefix) })
        }
        XCTAssertTrue(details.interfaces.contains { $0.name.hasPrefix("en") })
        XCTAssertEqual(details.interfaces.map(\.name), details.interfaces.map(\.name).sorted())
        XCTAssertEqual(details.connected.count + details.inactive.count, details.interfaces.count)
        XCTAssertTrue(details.connected.allSatisfy { $0.displayName == ($0.serviceName ?? $0.name) })
    }

    func testSecondaryNetworkServiceMergesIPv4AndIPv6MetadataWithoutClobbering() throws {
        let store: [String: [String: Any]] = [
            "State:/Network/Service/SVC-V4/IPv4": ["InterfaceName": "en0", "Addresses": ["192.168.1.5"], "SubnetMasks": ["255.255.255.0"], "Router": "192.168.1.1"],
            "State:/Network/Service/SVC-V4/DNS": ["ServerAddresses": ["1.1.1.1", "2606:4700:4700::1111"]],
            "State:/Network/Service/SVC-V6/IPv6": ["InterfaceName": "en0", "Addresses": ["2001:db8::5"], "Router": "fe80::1"],
            "State:/Network/Service/SVC-V6/DNS": ["ServerAddresses": ["2001:4860:4860::8888"]],
            "State:/Network/Service/SVC-V4-NEW/IPv4": ["InterfaceName": "en0", "Addresses": ["10.0.0.9"], "SubnetMasks": ["255.255.0.0"], "Router": "10.0.0.1"],
            "State:/Network/Service/SVC-V4-NEW/DNS": ["ServerAddresses": ["8.8.8.8"]],
        ]
        let merged = NetworkDetailsSampler.serviceDetails(v4Keys: ["State:/Network/Service/SVC-V4/IPv4"], v6Keys: ["State:/Network/Service/SVC-V6/IPv6"], value: { store[$0] })
        let en0 = try XCTUnwrap(merged["en0"])
        XCTAssertEqual(en0.ipv4, NetworkIPv4(addresses: ["192.168.1.5"], subnetMask: "255.255.255.0", router: "192.168.1.1", dns: ["1.1.1.1"]))
        XCTAssertEqual(en0.ipv6, NetworkIPv6(addresses: ["2001:db8::5"], router: "fe80::1", dns: ["2001:4860:4860::8888"]))
        let info = NetworkDetailsSampler.interfaceInfo(name: "en0", addresses: [], isUp: true, metadata: .init(names: ["en0": "Wi-Fi"], services: merged, wifiInterfaces: ["en0"], location: nil))
        XCTAssertTrue(info.ipv4 == en0.ipv4 && info.ipv6 == en0.ipv6)

        // A later IPv4-only service updates IPv4 while preserving the earlier IPv6 metadata.
        let v4Updated = NetworkDetailsSampler.serviceDetails(v4Keys: ["State:/Network/Service/SVC-V4/IPv4", "State:/Network/Service/SVC-V4-NEW/IPv4"], v6Keys: ["State:/Network/Service/SVC-V6/IPv6"], value: { store[$0] })
        XCTAssertTrue(v4Updated["en0"]?.ipv4?.addresses == ["10.0.0.9"] && v4Updated["en0"]?.ipv6 == en0.ipv6)
    }

    func testNetworkMountSkipsBlockingResourceValuesLookup() {
        for (mount, kind, rawFree, important, localized, expectedLookups, expectedKeys, name, available, purgeable, usedFraction) in [
            ("/Volumes/NAS", VolumeClass.network, UInt64(400), Int64(700), "Ignored", 0, Set<URLResourceKey>(), "NAS", UInt64(400), nil as UInt64?, 0.6),
            ("/", .local, 300, 500, "System SSD", 1, [.volumeAvailableCapacityForImportantUsageKey, .volumeLocalizedNameKey], "System SSD", 500, 200, 0.5),
        ] {
            var lookupCount = 0, requestedKeys: Set<URLResourceKey> = []
            let snapshot = DiskSampler.volumeSnapshot(mountPoint: mount, kind: kind, totalBytes: 1_000, rawFreeBytes: rawFree) { _, keys in
                lookupCount += 1
                requestedKeys = keys
                return (importantAvailable: important, localizedName: localized)
            }
            XCTAssertTrue(lookupCount == expectedLookups && requestedKeys == expectedKeys && snapshot.kind == kind && snapshot.name == name)
            XCTAssertEqual([snapshot.availableBytes, snapshot.purgeableBytes], [available, purgeable])
            XCTAssertEqual(snapshot.usedFraction, usedFraction, accuracy: 1e-9)
        }
    }

    func testLocalSystemSourceDefersSystemSamplerCreationUntilStart() async throws {
        try await withRunningSource(LocalSystemSource(resource: Self.resource, interval: 0.1)) { _ = try await nextBatch(from: &$0) }
        let (source, createdCount) = makeTrackedSource()
        XCTAssertEqual(createdCount(), 0, "constructing LocalSystemSource must not build SystemSampler synchronously")
        await assertAsync(false, await source.isSamplerInitialized)
        try await withRunningSource(source) { _ = try await nextBatch(from: &$0) }
        XCTAssertEqual(createdCount(), 1, "start() initializes SystemSampler once off-main")
    }

    func testPauseGateLifecycleCancellationAndRepeatedResumeCycles() async throws {
        // 1. Stopping while paused before ever resuming finishes the stream without constructing SystemSampler.
        let (neverUnpaused, neverCreated) = makeTrackedSource()
        try await withRunningSource(neverUnpaused, paused: true) { _ in
            try await Task.sleep(for: .milliseconds(25))
            XCTAssertEqual(neverCreated(), 0)
            await assertAsync(false, await neverUnpaused.isSamplerInitialized)
        }
        XCTAssertEqual(neverCreated(), 0)
        await assertStreamFinished(neverUnpaused)

        // 2. Paused loop suspends with zero clock wakes, resumes promptly, re-parks on pause, and stops cleanly.
        let spy = SpyLoopClock(), (resumedSource, createdCount) = makeTrackedSource(interval: 30, loopClock: spy.loopClock)
        try await withRunningSource(resumedSource, paused: true) { iterator in
            await waitPaused(resumedSource)
            try await Task.sleep(for: .milliseconds(80))
            XCTAssertEqual([spy.sleepCallCount, createdCount()], [0, 0])
            _ = try await assertImmediateWake(spy, expectedSleeps: 1, iterator: &iterator) { await resumedSource.setPaused(false) }
            XCTAssertTrue(createdCount() == 1 && spy.lastTolerance == LocalSystemSource.sleepTolerance(for: 30, lowPowerMode: false))
            await resumedSource.setPaused(true)
            await waitPaused(resumedSource)
            try await assertNoWake(spy, expectedSleeps: spy.sleepCallCount) {}
        }
        await assertAsync(false, await resumedSource.isSuspendedInPauseGate)

        // 3. Direct loop-task cancellation releases the single pause waiter safely; repeated cycles reuse it cleanly.
        let (cancelSource, _) = makeTrackedSource(interval: 30)
        try await withRunningSource(cancelSource, paused: true) { _ in
            await waitPaused(cancelSource)
            await cancelSource.cancelLoopForTesting()
            await waitPaused(cancelSource, false)
            await cancelSource.setPaused(false)
        }
        await assertStreamFinished(cancelSource)

        let gateClock = GatedLoopClock()
        try await withClockedSource(gateClock, interval: 30, paused: true) { cycleSource, iterator in
            for _ in 0..<3 {
                await waitPaused(cycleSource)
                await cycleSource.setPaused(false)
                _ = try await nextBatch(from: &iterator)
                await waitUntil { await gateClock.isWaiting }
                await cycleSource.setPaused(true)
            }
        }
    }

    func testSleepToleranceAndIdleSlowMultipleRelaxGentlyInLowPowerMode() async {
        for (interval, lowPower, expectedMs) in [
            (0.5, false, 50), (1.0, false, 100), (2.0, false, 200), (5.0, false, 500), (10.0, false, 500),
            (0.5, true, 100), (1.0, true, 200), (2.0, true, 400), (5.0, true, 1_000),
        ] { XCTAssertEqual(LocalSystemSource.sleepTolerance(for: interval, lowPowerMode: lowPower), .milliseconds(expectedMs)) }
        for (fast, watched, lowPower, expected) in [
            (1.0, false, false, 8), (1.0, false, true, 16), (2.0, false, true, 8),
            (3.0, false, true, 6), (1.0, true, true, 4), (2.0, true, true, 2),
        ] { XCTAssertEqual(LocalSystemSource.slowMultiple(fast: fast, watched: watched, lowPowerMode: lowPower), expected) }

        let (source, _) = makeTrackedSource(interval: 1)
        await assertAsync(false, await source.effectiveLowPowerMode)
        await source.setLowPowerMode(true)
        await assertAsync(true, await source.effectiveLowPowerMode)
        await source.stop()
    }

    func testSamplerBaselineResetAndLocalSourceResumeDropStaleDeltas() async throws {
        var counter = RateCounter<UInt64>()
        for (value, at, resetFirst, expected) in [
            (UInt64(100), 100.0, false, nil), (300, 102, false, (100, 300)),
            (9_000, 500, true, nil), (9_400, 502, false, (9_000, 9_400)),
        ] as [(UInt64, TimeInterval, Bool, (UInt64, UInt64)?)] {
            if resetFirst { counter.reset() }
            let step = counter.advance(to: value, uptime: at)
            if let (prev, curr) = expected {
                let unwrapped = try XCTUnwrap(step)
                XCTAssertEqual([unwrapped.previous, unwrapped.current], [prev, curr])
                XCTAssertEqual(unwrapped.interval, 2, accuracy: 1e-6)
            } else { XCTAssertNil(step) }
        }

        var uptime: TimeInterval = 1_000
        func assertResetRebaselines<V, R>(_ label: String, values: [V], assign: (V) -> Void, reset: () -> Void, read: () -> R?, verify: (R) throws -> Void) throws {
            for (index, delta) in [(0, 0.0), (1, 2.0), (2, 600.0), (3, 2.0)] {
                if index == 2 { reset() }
                uptime += delta
                assign(values[index])
                switch index {
                case 0: XCTAssertNil(read())
                case 1: XCTAssertNotNil(read())
                case 2: XCTAssertNil(read(), "first \(label) read after resetBaselines must re-baseline")
                default: try verify(try XCTUnwrap(read()))
                }
            }
        }

        var diskTotals: (read: UInt64, write: UInt64) = (0, 0)
        let disk = DiskSampler(releaseEntry: { _ in }, uptime: { uptime }, readTotals: { diskTotals })
        disk.updateVolumeDevices(["/Volumes/Data": "disk7s1"])
        try assertResetRebaselines("disk", values: [(UInt64(1_000), UInt64(500)), (5_000, 2_500), (500_000, 250_000), (504_000, 252_000)], assign: { diskTotals = $0 }, reset: { disk.resetBaselines() }, read: { () -> ((read: Double, write: Double), VolumeActivity)? in
            let activity = disk.ratesAndTotals(), vol = disk.volumeActivities(uptime: uptime) { _ in diskTotals }["/Volumes/Data"]
            if diskTotals.read == 500_000 { XCTAssertEqual(activity.totals, DiskByteTotals(read: 500_000, write: 250_000)) }
            guard let rates = activity.rates, let vol else {
                XCTAssertTrue(activity.rates == nil && vol == nil)
                return nil
            }
            return (rates, vol)
        }) {
            XCTAssertTrue(abs($0.0.read - 2_000) < 1e-6 && abs($0.0.write - 1_000) < 1e-6 && $0.1 == VolumeActivity(readBytesPerSecond: 2_000, writeBytesPerSecond: 1_000))
        }
        var netTotals: NetworkSampler.Totals = (0, 0, [:])
        let network = NetworkSampler(uptime: { uptime }, readTotals: { netTotals })
        try assertResetRebaselines("network", values: [(UInt64(1_000), UInt64(500)), (5_000, 2_500), (900_000, 400_000), (904_000, 402_000)], assign: { netTotals = ($0.0, $0.1, ["en0": .init(received: $0.0, sent: $0.1)]) }, reset: { network.resetBaselines() }, read: { network.sample() }) {
            XCTAssertTrue(abs($0.receivedBytesPerSecond - 2_000) < 1e-6 && abs($0.sentBytesPerSecond - 1_000) < 1e-6)
        }
        let cpuKey = PowerSampler.ChannelKey(group: "CLPC", name: "CPU Energy")
        var powerCounters: [PowerSampler.ChannelKey: Double] = [:]
        let power = PowerSampler(uptime: { uptime }, readCounters: { powerCounters })
        try assertResetRebaselines("power", values: [1_000.0, 5_000, 500_000, 506_000], assign: { powerCounters = [cpuKey: $0] }, reset: { power.resetBaselines() }, read: { power.sample() }) {
            XCTAssertEqual(try XCTUnwrap($0.cpuWatts), 3.0, accuracy: 1e-6)
        }
        let gateClock = GatedLoopClock()
        try await withClockedSource(gateClock, interval: 0.25) { source, iterator in
            func releaseNextTick() async throws -> SourceBatch {
                await waitUntil { await gateClock.isWaiting }
                try await Task.sleep(for: .milliseconds(250))
                await gateClock.releaseOne()
                return try await nextBatch(from: &iterator)
            }
            func assertLiveRates(_ batch: SourceBatch) {
                for metric in [M.cpuUtilization, M.diskIO] { XCTAssertFalse(samples(in: batch, named: metric).isEmpty) }
            }
            let firstBatch = try await nextBatch(from: &iterator)
            XCTAssertEqual(firstBatch.unavailable[try localIdentity(M.cpuUtilization)], .noData)
            assertLiveRates(try await releaseNextTick())
            let firstAfterResume = try await pauseAndResumeOnce(source, clock: gateClock, iterator: &iterator)
            for metric in [M.cpuUtilization, M.diskIO, M.networkIO] { XCTAssertEqual(firstAfterResume.unavailable[try localIdentity(metric)], .noData) }
            XCTAssertTrue(samples(in: firstAfterResume, named: M.cpuUtilization).isEmpty)
            for metric in [M.memoryPageIns, M.memoryPageOuts] { XCTAssertEqual(samples(in: firstAfterResume, named: metric).first?.value, .scalar(0)) }
            assertLiveRates(try await releaseNextTick())
        }
    }

    func testResumeResetClearsProcessAndNetworkDetailsWithoutEagerInitialization() async throws {
        let start = Date(timeIntervalSince1970: 2_000)
        func loadLocation(_ sampler: NetworkDetailsSampler, at date: Date, _ location: String, loads: inout Int) -> NetworkDetailsSampler.CachedMetadata {
            sampler.refreshCacheIfNeeded(now: date, interfaceAddresses: ["en0": []]) {
                loads += 1
                return .init(names: [:], services: [:], wifiInterfaces: [], location: location)
            }
        }
        let detailsSampler = NetworkDetailsSampler()
        var loads = 0
        for (offset, name, invalidate, expectedLoads, expectedLocation) in [
            (0.0, "Home", false, 1, "Home"), (5.0, "Skip", false, 1, "Home"), (6.0, "Office", true, 2, "Office"),
        ] {
            if invalidate { detailsSampler.invalidateCache() }
            let cached = loadLocation(detailsSampler, at: start.addingTimeInterval(offset), name, loads: &loads)
            XCTAssertTrue(loads == expectedLoads && cached.location == expectedLocation)
        }
        let lazyClock = GatedLoopClock()
        try await withClockedSource(lazyClock, interval: 1, demand: .idle) { lazySource, iter in
            _ = await iter.next()
            try await pauseAndResumeOnce(lazySource, clock: lazyClock, iterator: &iter)
            await assertAsync(false, await lazySource.isProcessSamplerInitialized)
            await assertAsync(false, await lazySource.isNetworkDetailsSamplerInitialized)
        }
        let uptime = OSAllocatedUnfairLock<TimeInterval>(initialState: 500)
        let processSampler = ProcessSampler(uptime: { uptime.withLock { $0 } }), activeDetails = NetworkDetailsSampler()
        func worker(cpu: UInt64, read: UInt64, write: UInt64) -> ProcessSampler.Entry {
            .init(pid: 88, name: "worker", reading: .init(cpuTime: cpu, diskRead: read, diskWritten: write, memory: 4_096))
        }
        _ = await processSampler.sample(entries: [worker(cpu: 1_000_000, read: 1_000, write: 500)])
        var activeLoads = 0
        _ = loadLocation(activeDetails, at: start, "BeforeSleep", loads: &activeLoads)
        XCTAssertEqual(activeLoads, 1)
        let activeClock = GatedLoopClock()
        try await withClockedSource(activeClock, interval: 1, demand: .idle, processSampler: processSampler, networkDetailsSampler: activeDetails) { activeSource, iter in
            _ = await iter.next()
            try await pauseAndResumeOnce(activeSource, clock: activeClock, iterator: &iter)
            uptime.withLock { $0 += 2 }
            await assertAsync(true, await processSampler.sample(entries: [worker(cpu: 25_000_000, read: 5_000, write: 2_500)]) == nil)
            let afterResume = loadLocation(activeDetails, at: start.addingTimeInterval(10), "AfterWake", loads: &activeLoads)
            XCTAssertTrue(activeLoads == 2 && afterResume.location == "AfterWake")
        }
    }

    func testUnstoppedLocalSystemSourceDeallocatesCleanlyAfterLoopExits() async throws {
        func assertDeallocates(_ message: String, expectFirstBatch: Bool = true, setup: () async throws -> LocalSystemSource) async throws {
            var iterator: AsyncStream<SourceBatch>.AsyncIterator
            weak var weakSource: LocalSystemSource?
            do {
                let source = try await setup()
                weakSource = source
                iterator = source.batches.makeAsyncIterator()
                if expectFirstBatch { _ = try await nextBatch(from: &iterator) }
            }
            await waitUntil(message) { weakSource == nil }
            await assertAsync(true, await iterator.next() == nil)
        }
        struct LoopStopError: Error {}
        let clock = ContinuousClock(), exitingClock = LocalSystemSource.LoopClock(now: { clock.now }, sleep: { _, _ in throw LoopStopError() })
        try await assertDeallocates("unstopped source must deallocate after loop exits") {
            let (source, _) = self.makeTrackedSource(interval: 0.25, loopClock: exitingClock)
            try await source.start()
            return source
        }
        try await assertDeallocates("unstopped paused source must deallocate after cancellation", expectFirstBatch: false) {
            let (source, _) = self.makeTrackedSource(interval: 30)
            await source.setPaused(true)
            try await source.start()
            await self.waitPaused(source)
            await source.cancelLoopForTesting()
            return source
        }
    }

    func testRisingDemandWakesRunningSourceImmediatelyWhileShrinkingIdenticalAndPausedDoNot() async throws {
        try await withSpySource(demand: .idle) { source, spy, initial, iterator in
            XCTAssertNil(initial.details?.network)
            try await assertNoWake(spy, expectedSleeps: 1) { await source.setDemand(.idle) }
            for (demand, expectSlow, expectedSleep) in [
                (CollectionDemand(watchesSlowMetrics: false, watchesNetworkDetails: true), false, 2), (.all, true, 3),
            ] {
                let batch = try await assertImmediateWake(spy, expectedSleeps: expectedSleep, iterator: &iterator) { await source.setDemand(demand) }
                XCTAssertNotNil(batch.details?.network)
                XCTAssertEqual(!samples(in: batch, named: BuiltinMetrics.diskVolumeUsed).isEmpty, expectSlow)
            }
            try await assertNoWake(spy, expectedSleeps: 3) {
                await source.setDemand(CollectionDemand(watchesSlowMetrics: true, watchesNetworkDetails: false))
                await source.setDemand(.idle)
            }
            await source.setPaused(true)
            await waitPaused(source)
            try await assertNoWake(spy, expectedSleeps: 3) { await source.setDemand(.all) }
            await assertAsync(true, await source.isSuspendedInPauseGate)
        }
    }

    func testMenuBarNetworkStatusSkipsWiFiRadioUntilWiFiDemandRises() async throws {
        let statusOnly = CollectionDemand(watchesSlowMetrics: false, watchesNetworkDetails: true)
        let withWiFi = CollectionDemand(watchesSlowMetrics: false, watchesNetworkDetails: true, watchesWiFiRadio: true)
        XCTAssertEqual([CollectionDemand.idle.watchesWiFiRadio, CollectionDemand.all.watchesWiFiRadio, statusOnly.watchesWiFiRadio], [false, true, false])
        let wifiReads = OSAllocatedUnfairLock(initialState: 0)
        let detailsSampler = NetworkDetailsSampler { _ in
            wifiReads.withLock { $0 += 1 }
            return NetworkWiFi(phyMode: "802.11ax", band: "5GHz", transmitRateMbps: 866, rssi: -55, noise: -90, channel: "36 (80 MHz)")
        }
        try await withSpySource(demand: statusOnly, networkDetailsSampler: detailsSampler) { source, spy, first, iterator in
            let firstNetwork = try XCTUnwrap(first.details?.network)
            XCTAssertTrue(detailsSampler.lastSampleIncludedWiFi == false && wifiReads.withLock { $0 } == 0 && firstNetwork.interfaces.allSatisfy { $0.wifi == nil })
            let second = try await assertImmediateWake(spy, expectedSleeps: 2, iterator: &iterator) { await source.setDemand(withWiFi) }
            XCTAssertTrue(second.details?.network != nil && detailsSampler.lastSampleIncludedWiFi == true)
            try await assertNoWake(spy, expectedSleeps: 2) { await source.setDemand(statusOnly) }
        }
    }

    func testReenablingFrequencyMonitoringResetsBaselineAndWakesImmediately() async throws {
        try await withSpySource(demand: .all) { source, spy, _, iterator in
            try await assertNoWake(spy, expectedSleeps: 1) { await source.setMonitoringFrequency(false) }
            let batch = try await assertImmediateWake(spy, expectedSleeps: 2, iterator: &iterator) { await source.setMonitoringFrequency(true) }
            XCTAssertTrue(try !samples(in: batch, named: BuiltinMetrics.diskVolumeUsed).isEmpty
                          && batch.unavailable[localIdentity(BuiltinMetrics.cpuFrequency)] != .notMonitored
                          && samples(in: batch, named: BuiltinMetrics.cpuFrequency).isEmpty)
            try await assertNoWake(spy, expectedSleeps: 2) { await source.setMonitoringFrequency(true) }
        }
    }

    func testCPUUsageRatiosPerCoreAndEdgeCases() throws {
        let single = try XCTUnwrap(CPUUsage.snapshot(previous: [CPUTicks(user: 100, system: 100, idle: 100, nice: 0)], current: [CPUTicks(user: 150, system: 125, idle: 225, nice: 0)]))
        for (actual, expected) in [(single.total, 0.375), (single.user, 0.25), (single.system, 0.125)] { XCTAssertEqual(actual, expected, accuracy: 1e-6) }
        let zero = CPUTicks(user: 0, system: 0, idle: 0, nice: 0), steady = [CPUTicks(user: 1, system: 2, idle: 3, nice: 4)]
        let multi = try XCTUnwrap(CPUUsage.snapshot(previous: [zero, zero, zero], current: [CPUTicks(user: 100, system: 0, idle: 0, nice: 0), CPUTicks(user: 0, system: 0, idle: 100, nice: 0), zero]))
        XCTAssertTrue(single.perCore == [0.375] && multi.perCore == [1, 0, 0] && abs(multi.total - 0.5) < 1e-6)
        XCTAssertTrue(CPUUsage.snapshot(previous: steady, current: steady) == nil && CPUUsage.snapshot(previous: [zero], current: []) == nil)
    }

    func testCPUUsageAndMemoryPageCountersHandleUInt32MaxWraparound() throws {
        // Every CPUTicks lane wraps past UInt32.max simultaneously across cores.
        let prev = [
            CPUTicks(user: UInt32.max - 19, system: UInt32.max - 9, idle: UInt32.max - 49, nice: UInt32.max - 4),
            CPUTicks(user: UInt32.max, system: 10, idle: UInt32.max - 2, nice: 0),
        ]
        let curr = [
            CPUTicks(user: 5, system: 15, idle: 10, nice: 5), // deltas: user=25, nice=10, sys=25, idle=60 -> busy=60/120 = 0.5
            CPUTicks(user: 0, system: 10, idle: 0, nice: 0),  // deltas: user=1, nice=0, sys=0, idle=3 -> busy=1/4 = 0.25
        ]
        let wrapped = try XCTUnwrap(CPUUsage.snapshot(previous: prev, current: curr))
        XCTAssertEqual(wrapped.perCore.count, 2)
        XCTAssertEqual(wrapped.perCore[0], 0.5, accuracy: 1e-9)
        XCTAssertEqual(wrapped.perCore[1], 0.25, accuracy: 1e-9)
        XCTAssertEqual(wrapped.user, 36.0 / 124.0, accuracy: 1e-9)
        XCTAssertEqual(wrapped.system, 25.0 / 124.0, accuracy: 1e-9)
        XCTAssertEqual(wrapped.total, 61.0 / 124.0, accuracy: 1e-9)

        // Memory page counters cross UInt32.max cleanly in 64-bit arithmetic and never underflow on counter reset/wrap.
        let max32 = UInt64(UInt32.max)
        XCTAssertEqual(RateCounter.monotonicDelta(from: nil, to: max32), 0)
        XCTAssertEqual(RateCounter.monotonicDelta(from: max32 - 5, to: max32 + 10), 15)
        XCTAssertEqual(RateCounter.monotonicDelta(from: max32, to: max32), 0)
        XCTAssertEqual(RateCounter.monotonicDelta(from: max32, to: 12), 12)
        XCTAssertEqual(RateCounter.monotonicDelta(from: UInt64.max, to: 7), 7)
    }
}

final class GPUSamplerTests: XCTestCase {
    func testGPUReadingIsPlausibleOrAbsent() throws {
        guard let snapshot = GPUSampler().sample() else { throw XCTSkip("no IOAccelerator on this machine; run `ioreg -r -c IOAccelerator -d 1` to inspect") }
        XCTAssertTrue((snapshot.utilization.map { (0...1).contains($0) } ?? true) && (snapshot.usedBytes.map { $0 > 0 } ?? true) && (snapshot.utilization != nil || snapshot.usedBytes != nil))
    }
    func testClampedBytesAndSnapshotRejectNonFiniteAndOutOfRangeValues() {
        for bad in [Double.nan, .infinity, -.infinity, -1, Double(UInt64.max), 1e30] { XCTAssertNil(GPUSampler.clampedBytes(bad)) }
        XCTAssertEqual([GPUSampler.clampedBytes(0), GPUSampler.clampedBytes(4_096)], [0, 4_096])
        func stats(util: Double? = nil, inUse: Double, alloc: Double) -> [[String: Any]] {
            var dict: [String: Any] = ["In use system memory": NSNumber(value: inUse), "Alloc system memory": NSNumber(value: alloc)]
            if let util { dict["Device Utilization %"] = NSNumber(value: util) }
            return [dict]
        }
        for invalid in [stats(util: .nan, inUse: .infinity, alloc: .infinity), stats(inUse: Double(UInt64.max), alloc: 1_024)] { XCTAssertNil(GPUSampler.snapshot(from: invalid)) }
        let valid = GPUSampler.snapshot(from: stats(util: 42, inUse: 1e30, alloc: 1_024))
        XCTAssertTrue(valid?.utilization == 0.42 && valid?.usedBytes == nil)
    }
}

final class CoreTopologyTests: XCTestCase {
    func testClustersCoverEveryCoreOrAreUnknown() throws {
        guard let clusters = CoreTopology.clusters() else { throw XCTSkip("this machine's device tree does not name core clusters") }
        XCTAssertTrue(try !clusters.isEmpty && clusters.count == Int(XCTUnwrap(Sysctl.value("hw.ncpu") as Int32?)) && clusters.allSatisfy { $0 == .efficiency || $0 == .performance })
    }
    func testSysctlWidthMatchingAndModelIdentifier() throws {
        XCTAssertGreaterThan(try XCTUnwrap(Sysctl.value("hw.ncpu") as Int32?), 0)
        XCTAssertNil(Sysctl.value("hw.ncpu") as Int64?, "4-byte hw.ncpu must be rejected when read as 8-byte Int64")
        let model = try XCTUnwrap(Sysctl.modelIdentifier())
        XCTAssertTrue(!model.isEmpty && model == Sysctl.string("hw.model") && Sysctl.string("stat3.nonexistent.sysctl.key") == nil)
    }
}

final class DemandTests: XCTestCase {
    func testSlowMetricClassificationDemandAndIntervalBackoff() {
        let m = BuiltinMetrics.self
        for (metric, expected) in [
            (m.cpuTemperature, true), (m.powerTotal, true), (m.batteryLevel, true), (m.batteryPower, true),
            (m.cpuFrequency, true), (m.gpuUtilization, true), (m.cpuUtilization, false), (m.memoryUtilization, false), (m.networkIO, false),
        ] { XCTAssertEqual(SlowMetrics.contains(metric.name), expected, metric.name.rawValue) }
        let cpu = m.cpuUtilization.name, temp = m.cpuTemperature.name
        XCTAssertEqual([SlowMetrics.needed(by: [.local(cpu)]), SlowMetrics.needed(by: [.local(cpu), .local(temp)]), SlowMetrics.needed(by: [])], [false, true, false])
        for (fast, watched, expected) in [(2.0, true, 4.0), (2, false, 8), (1, true, 4), (5, true, 10), (12, false, 12), (0.5, false, 8), (3, true, 6), (3, false, 9)] {
            XCTAssertEqual(LocalSystemSource.slowInterval(fast: fast, watched: watched), expected)
        }
    }
    func testTheSamplerSkipsTheSlowHalfWhenNothingShowsIt() throws {
        let sampler = SystemSampler(resource: "test", interval: 2), fast = sampler.sample(includeSlow: false)
        XCTAssertTrue(!fast.samples.isEmpty && fast.samples.allSatisfy { !SlowMetrics.contains($0.series.metric.name) } && fast.expectedIntervals.values.allSatisfy { $0 == 2 })
        let full = sampler.sample(includeSlow: true, slowInterval: 8), slowKeys = full.samples.filter { SlowMetrics.contains($0.series.metric.name) }
        try XCTSkipIf(slowKeys.isEmpty, "this machine exposes no slow metric")
        XCTAssertEqual(full.expectedIntervals[slowKeys[0].series], 8, "slow series age at the slow interval, so a skipped tick is not stale")
    }
}

final class CollectionGridTests: XCTestCase {
    private let origin = Date(timeIntervalSince1970: 1_000)
    private func tick(_ offset: TimeInterval) -> Date { origin.addingTimeInterval(offset) }

    func testSlotsNextTicksDriftAndMonotonicClocks() {
        let grid = CollectionGrid(origin: origin, base: 2)
        for (offset, expected) in [(0.0, 0), (1.9, 0), (2.0, 1), (7.5, 3), (-0.5, -1), (-2.0, -1)] { XCTAssertEqual(grid.slot(at: tick(offset)), expected, "offset \(offset)") }
        for (after, expected) in [(0.4, 2.0), (2, 4), (2.001, 4), (14.2, 16)] { XCTAssertEqual(grid.nextTick(after: tick(after)), tick(expected)) }
        XCTAssertEqual(grid.slot(at: grid.nextTick(after: tick(14.2))), 8)
        var now = origin
        for step in 1...10 {
            now = grid.nextTick(after: now)
            XCTAssertEqual(now.timeIntervalSince(origin), Double(step) * 2, accuracy: 1e-9)
        }
        let monotonicOrigin = ContinuousClock().now
        XCTAssertEqual([grid.slot(at: monotonicOrigin, origin: monotonicOrigin), grid.slot(at: monotonicOrigin.advanced(by: .seconds(5.5)), origin: monotonicOrigin)], [0, 2])
        XCTAssertEqual(monotonicOrigin.duration(to: grid.nextTick(after: monotonicOrigin.advanced(by: .seconds(4)), origin: monotonicOrigin)), .seconds(6))
    }
    func testSlowLaneDueSlotsAndWholeTickMultiples() {
        let grid = CollectionGrid(origin: origin, base: 2)
        for (slot, every, lastSlowSlot, expected) in [
            (0, 4, nil as Int?, true), (3, 4, nil, true), (5, 4, 5, false), (6, 4, 5, false), (8, 4, 5, false),
            (9, 4, 5, true), (10, 4, 5, true), (4, 4, 5, true), (7, 1, 7, false), (8, 1, 7, true), (8, 0, 7, true),
        ] { XCTAssertEqual(grid.isDue(slot: slot, every: every, lastSlowSlot: lastSlowSlot), expected, "slot=\(slot) every=\(every)") }
        for (target, base, expected) in [(4.0, 2.0, 2), (8, 2, 4), (8, 1, 8), (4, 1, 4), (4, 0.5, 8), (4, 0.1, 40), (8, 3, 3), (4, 3, 2), (12, 12, 1), (4, 5, 1)] {
            XCTAssertEqual(CollectionGrid.multiple(for: target, base: base), expected, "\(target)/\(base)")
        }
        for base in [0.5, 1, 2, 3, 4, 5, 12] {
            for watched in [true, false] {
                let interval = LocalSystemSource.slowInterval(fast: base, watched: watched), ticks = interval / base
                XCTAssertTrue(abs(ticks - ticks.rounded()) < 1e-9 && interval >= base)
            }
        }
    }

    func testSlotGuardsAgainstNonFiniteAndOutOfRangeElapsedValues() {
        let grid = CollectionGrid(origin: origin, base: 2)
        XCTAssertEqual(grid.slot(elapsed: .nan), 0)
        XCTAssertEqual(grid.slot(elapsed: .infinity), Int.max - 1)
        XCTAssertEqual(grid.slot(elapsed: -.infinity), Int.min)
        XCTAssertEqual(grid.slot(elapsed: 1e30), Int.max - 1)
        XCTAssertEqual(grid.slot(elapsed: -1e30), Int.min)
        XCTAssertEqual(grid.slot(elapsed: Double(Int.max) * 2), Int.max - 1)
        XCTAssertGreaterThan(grid.nextTickOffset(after: 1e30), 0)
        XCTAssertEqual(CollectionGrid.multiple(for: .nan, base: 1), 1)
        XCTAssertEqual(CollectionGrid.multiple(for: .infinity, base: 1), 1)
        XCTAssertEqual(CollectionGrid.multiple(for: 1e30, base: 1), Int.max)
        XCTAssertEqual(LocalSystemSource.slowMultiple(fast: 1e-300, watched: false, lowPowerMode: true), Int.max)
    }
}

private protocol TestLoopClock { var loopClock: LocalSystemSource.LoopClock { get } }

private final class SpyLoopClock: TestLoopClock, Sendable {
    private let state = OSAllocatedUnfairLock<(sleeps: Int, tolerance: Duration?)>(initialState: (0, nil))
    private let clock = ContinuousClock()
    var sleepCallCount: Int { state.withLock(\.sleeps) }
    var lastTolerance: Duration? { state.withLock(\.tolerance) }
    var loopClock: LocalSystemSource.LoopClock {
        LocalSystemSource.LoopClock(now: { self.clock.now }, sleep: { deadline, tolerance in
            self.state.withLock { $0 = ($0.sleeps + 1, tolerance) }
            try await self.clock.sleep(until: deadline, tolerance: tolerance)
        })
    }
}

private actor GatedLoopClock: TestLoopClock {
    private let clock = ContinuousClock()
    private var waiter: CheckedContinuation<Void, Error>?
    var isWaiting: Bool { waiter != nil }
    func releaseOne() { resumeWaiter(with: .success(())) }
    private func resumeWaiter(with result: Result<Void, Error>) {
        defer { waiter = nil }
        waiter?.resume(with: result)
    }
    private func waitForRelease() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { c.resume(throwing: CancellationError()) } else { waiter = c }
            }
        } onCancel: { Task(priority: .utility) { await self.resumeWaiter(with: .failure(CancellationError())) } }
    }
    nonisolated var loopClock: LocalSystemSource.LoopClock { .init(now: { self.clock.now }, sleep: { _, _ in try await self.waitForRelease() }) }
}
