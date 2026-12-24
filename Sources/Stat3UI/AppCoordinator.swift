import Foundation
import Stat3Charts
import Stat3Model
import Stat3Sources
import Stat3Store

/// Owns the live data path: source -> memory buffers + SQLite -> immutable snapshots for the UI.
/// Only snapshots cross to the main actor so views never touch SQLite or a collector.
public actor AppCoordinator {
    public static let defaultMaximumExternalSeries = 2_048
    public static let defaultExternalSeriesStaleness: TimeInterval = 3_600
    public static let defaultLocalEphemeralStaleness: TimeInterval = 60
    public static let defaultMaintenanceInterval: TimeInterval = 600
    public static let defaultWriteFlushInterval: TimeInterval = 120
    public static let defaultWriteFlushSampleThreshold = 10_000
    public static let defaultMaximumPendingWriteSamples = 40_000
    static let maintenanceBatchThreshold = 60

    private let directory: URL, source: any MetricSource, otlpReceiver: OTLPReceiver?
    private let bootTime: Date?, hostResource: ResourceID?
    private let onSnapshot: @Sendable (AppSnapshot) -> Void
    private let maximumPoints, maximumExternalSeries, writeFlushSampleThreshold, maximumPendingWriteSamples: Int
    private let externalSeriesStaleness, localEphemeralStaleness, maintenanceInterval, writeFlushInterval: TimeInterval
    private nonisolated let retentionPolicy: RetentionPolicy

    private enum Lifecycle { case idle, starting, running, stopped }
    private struct ConnectedInterfaceSignature: Equatable { let name: String, addresses: [NetworkAddress] }
    private struct DeclaredMetricKey: Hashable { let source: SourceID, name: MetricName }
    private struct ResourceKey: Hashable { let source: SourceID, resource: ResourceID }
    private struct PendingWriteBuffer {
        var descriptors: [MetricIdentity: MetricDescriptor] = [:]
        var samples: [Sample] = []
        var samplesBySeries: [SeriesKey: [Sample]] = [:]
        var expectedIntervals: [SeriesKey: TimeInterval] = [:]
        var oldestBufferedAt: Date?

        var isEmpty: Bool { samples.isEmpty }
        var sampleCount: Int { samples.count }

        mutating func append(
            descriptors newDescriptors: [MetricDescriptor], samples newSamples: [Sample],
            expectedIntervals newIntervals: [SeriesKey: TimeInterval], at now: Date
        ) {
            guard !newSamples.isEmpty else { return }
            if oldestBufferedAt == nil { oldestBufferedAt = now }
            for descriptor in newDescriptors { descriptors[descriptor.identity] = descriptor }
            samples.append(contentsOf: newSamples)
            for sample in newSamples { samplesBySeries[sample.series, default: []].append(sample) }
            for (key, interval) in newIntervals { expectedIntervals[key] = interval }
        }

        mutating func clampOldest(to now: Date) {
            if let oldest = oldestBufferedAt, now < oldest { oldestBufferedAt = now }
        }

        mutating func trim(to limit: Int) {
            guard limit > 0, samples.count > limit else { return }
            samples.removeFirst(samples.count - limit)
            samplesBySeries.removeAll(keepingCapacity: true)
            var activeMetrics: Set<MetricIdentity> = [], activeSeries: Set<SeriesKey> = []
            for sample in samples {
                samplesBySeries[sample.series, default: []].append(sample)
                activeMetrics.insert(sample.series.metric)
                activeSeries.insert(sample.series)
            }
            descriptors = descriptors.filter { activeMetrics.contains($0.key) }
            expectedIntervals = expectedIntervals.filter { activeSeries.contains($0.key) }
        }

        mutating func clear() {
            descriptors.removeAll(keepingCapacity: true)
            samples.removeAll(keepingCapacity: true)
            samplesBySeries.removeAll(keepingCapacity: true)
            expectedIntervals.removeAll(keepingCapacity: true)
            oldestBufferedAt = nil
        }
    }
    private static let publicIPRefreshInterval: TimeInterval = 300, publicIPUnreachableRetryInterval: TimeInterval = 30
    private static let minimumFailedFlushRetryInterval: TimeInterval = 30

    private var lifecycle: Lifecycle = .idle
    private(set) var store: MetricStore?, task: Task<Void, Never>?
    private var publicIPTask: Task<Void, Never>?, series: [SeriesKey: SeriesState] = [:]
    private(set) var descriptors: [MetricIdentity: MetricDescriptor] = [:], expectedIntervals: [SeriesKey: TimeInterval] = [:]
    private var unavailable: [MetricIdentity: UnavailableReason] = [:]
    private(set) var counterRates = CounterRateDifferencer(), displays: [MetricIdentity: MetricDisplay] = [:]
    private var declarations: [SourceDeclaration], declaredDisplays: [DeclaredMetricKey: MetricDisplay]
    private var externalSeriesLastSeen: [SeriesKey: Date] = [:], externalIdentityLastSeen: [MetricIdentity: Date] = [:]
    private var localEphemeralLastSeen: [SeriesKey: Date] = [:]
    private var lastExternalPrune: Date = .distantPast, lastLocalPrune: Date = .distantPast, storeError: String?
    private(set) var sourceStartError: String?
    private var networkDetails: NetworkDetails?, diskByteTotals: DiskByteTotals?, battery: BatteryStatus?
    private var connectedNetworkSignature: [ConnectedInterfaceSignature]?
    private var volumeClasses: [String: VolumeClass] = [:], volumeActivity: [String: VolumeActivity] = [:]
    private var publicIP: PublicIPAddresses?, publicIPEnabled = false, publicIPFetchedAt: Date = .distantPast
    private var publicIPGeneration: UInt64 = 0, batchesSinceMaintenance = 0, lastMaintenanceAt: Date = .distantPast, isPaused = false
    private var demand = CollectionDemand.all, revision: UInt64 = 0, lastSnapshot: AppSnapshot?
    private var registeredSources: Set<SourceID> = [], registeredResources: Set<ResourceKey> = []
    private var pendingWrites = PendingWriteBuffer()
    private(set) var seededSince: Date?
    private var truncatedOnSeed: Set<SeriesKey> = [], lastEvictedAt: Date?, backwardResetAt: Date?, lastFailedFlushAt: Date?
    private(set) var storeRegisterCalls = 0, storeFlushCalls = 0, storeFlushAttempts = 0, storeMaintenanceCalls = 0, storeHistoryQueryCount = 0
    var pendingWriteSampleCount: Int { pendingWrites.sampleCount }
    private var failedFlushRetryInterval: TimeInterval {
        writeFlushInterval > 0 ? max(writeFlushInterval, Self.minimumFailedFlushRetryInterval) : Self.minimumFailedFlushRetryInterval
    }

    public init(
        directory: URL = ConfigurationStore.defaultDirectory, source: any MetricSource = LocalSystemSource(),
        otlpReceiver: OTLPReceiver? = nil, hostResource: ResourceID? = "local", maximumPoints: Int = 1_800,
        maximumExternalSeries: Int = AppCoordinator.defaultMaximumExternalSeries,
        externalSeriesStaleness: TimeInterval = AppCoordinator.defaultExternalSeriesStaleness,
        localEphemeralStaleness: TimeInterval = AppCoordinator.defaultLocalEphemeralStaleness,
        maintenanceInterval: TimeInterval = AppCoordinator.defaultMaintenanceInterval,
        writeFlushInterval: TimeInterval = AppCoordinator.defaultWriteFlushInterval,
        writeFlushSampleThreshold: Int = AppCoordinator.defaultWriteFlushSampleThreshold,
        maximumPendingWriteSamples: Int? = nil,
        retentionPolicy: RetentionPolicy = RetentionPolicy(), declarations: [SourceDeclaration]? = nil,
        onSnapshot: @escaping @Sendable (AppSnapshot) -> Void
    ) {
        (self.directory, self.source, self.otlpReceiver) = (directory, source, otlpReceiver ?? (source as? OTLPReceiver))
        (self.bootTime, self.hostResource, self.retentionPolicy, self.onSnapshot) = (source.bootTime(), hostResource, retentionPolicy, onSnapshot)
        (self.maximumPoints, self.maximumExternalSeries) = (max(maximumPoints, 2), max(maximumExternalSeries, 1))
        (self.externalSeriesStaleness, self.localEphemeralStaleness) = (max(externalSeriesStaleness, 1), max(localEphemeralStaleness, 1))
        self.maintenanceInterval = maintenanceInterval.isFinite ? max(maintenanceInterval, 0) : Self.defaultMaintenanceInterval
        self.writeFlushInterval = writeFlushInterval.isFinite ? max(writeFlushInterval, 0) : Self.defaultWriteFlushInterval
        self.writeFlushSampleThreshold = max(writeFlushSampleThreshold, 1)
        let defaultCap = max(Self.defaultMaximumPendingWriteSamples, self.writeFlushSampleThreshold)
        self.maximumPendingWriteSamples = max(maximumPendingWriteSamples ?? defaultCap, 1)
        self.declarations = declarations ?? ConfigurationStore(directory: directory).loadDeclarations().declarations
        self.declaredDisplays = Self.buildDeclaredDisplays(from: self.declarations)
    }

    public nonisolated var historyPolicy: RetentionPolicy { retentionPolicy }

    public func start() async {
        guard lifecycle == .idle else { return }
        lifecycle = .starting
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            store = try MetricStore(url: directory.appendingPathComponent("history.sqlite"))
            storeError = nil
        } catch { storeError = String(describing: error) }
        seedHistory()
        if let otlpReceiver, otlpReceiver.onListenerStateChange == nil {
            otlpReceiver.onListenerStateChange = { [weak self] _ in
                Task(priority: .utility) { await self?.publishListenerStateChange() }
            }
        }
        var startError: String?
        do { try await source.start() } catch { startError = String(describing: error) }
        guard lifecycle == .starting else {
            await tearDownSourceAndStore()
            return
        }
        (sourceStartError, lifecycle) = (startError, .running)
        task = Task(priority: .utility) { [weak self] in await self?.consume() }
        publishSnapshot()
    }

    public func setDemand(_ demand: CollectionDemand) async {
        self.demand = demand
        await source.setDemand(demand)
        if lifecycle == .running, publicIPEnabled, self.demand.watchesNetworkDetails { schedulePublicIPFetch() }
    }

    public func stop() async {
        lifecycle = .stopped
        task?.cancel()
        task = nil
        cancelPublicIPFetch()
        counterRates.removeAll()
        await tearDownSourceAndStore()
    }
    private func tearDownSourceAndStore() async {
        otlpReceiver?.onListenerStateChange = nil
        await source.stop()
        _ = flushPendingWrites()
        store?.close()
        pendingWrites.clear()
        lastFailedFlushAt = nil
        (store, registeredSources, registeredResources) = (nil, [], [])
    }

    /// Flushes any buffered samples to SQLite immediately.
    @discardableResult
    public func flush() -> Bool {
        guard store != nil else { return false }
        return flushPendingWrites()
    }

    /// Publishes a fresh snapshot immediately when an attached OTLP listener transitions state,
    /// even while local collection is paused.
    public func publishListenerStateChange() { if lifecycle == .running { publishSnapshot() } }

    public func setPaused(_ paused: Bool, now: Date = Date()) async {
        let wasPaused = isPaused
        isPaused = paused
        if wasPaused, !paused {
            for key in localEphemeralLastSeen.keys { localEphemeralLastSeen[key] = now }
            lastLocalPrune = now
        }
        await source.setPaused(paused)
        if paused { _ = flushPendingWrites() }
    }
    public func setFrequencyMonitored(_ monitored: Bool) async { await source.setMonitoringFrequency(monitored) }

    public func setDeclarations(_ newDeclarations: [SourceDeclaration]) {
        guard newDeclarations != declarations else { return }
        (declarations, declaredDisplays) = (newDeclarations, Self.buildDeclaredDisplays(from: newDeclarations))
        for (identity, descriptor) in descriptors { displays[identity] = resolvedDisplay(for: descriptor) }
        if lifecycle == .running { publishSnapshot() } else { revision &+= 1 }
    }

    public func setPublicIPEnabled(_ enabled: Bool) async {
        publicIPEnabled = enabled
        if !enabled {
            cancelPublicIPFetch()
            (publicIP, publicIPFetchedAt) = (nil, .distantPast)
        }
        guard lifecycle == .running else {
            if !enabled { revision &+= 1 }
            return
        }
        publishSnapshot()
        if enabled { schedulePublicIPFetch() }
    }

    private func cancelPublicIPFetch() {
        publicIPGeneration &+= 1
        publicIPTask?.cancel()
        publicIPTask = nil
    }

    public func currentSnapshot() -> AppSnapshot {
        for index in series.values.indices where series.values[index].needsOrderedPointsCache { series.values[index].cachedPoints() }
        let now = Date()
        let snapshot = AppSnapshot(
            series: SnapshotBuilder.series(from: series, unavailable: unavailable, expectedIntervals: expectedIntervals, displays: displays, at: now),
            descriptors: descriptors, unavailable: unavailable, hostResource: hostResource, storeError: storeError,
            network: networkDetails, sourceHealth: source.healthBySource, otlpListener: source.listenerState,
            declarations: declarations, volumeClasses: volumeClasses, volumeActivity: volumeActivity,
            diskByteTotals: diskByteTotals, publicIP: publicIP, bootTime: bootTime, battery: battery, generatedAt: now, revision: revision
        )
        lastSnapshot = snapshot
        return snapshot
    }

    /// Returns `nil` when `revision`, live non-revision fields, and freshness deadlines are unchanged.
    public func currentSnapshot(ifChangedSince revision: UInt64) -> AppSnapshot? {
        guard revision == self.revision, let s = lastSnapshot, s.revision == revision,
              s.hostResource == hostResource, s.storeError == storeError, s.network == networkDetails,
              s.volumeClasses == volumeClasses, s.volumeActivity == volumeActivity,
              s.diskByteTotals == diskByteTotals, s.publicIP == publicIP, s.bootTime == bootTime,
              s.battery == battery, s.sourceHealth == source.healthBySource, s.otlpListener == source.listenerState,
              s.declarations == declarations, !SnapshotBuilder.needsRefresh(s, at: Date()) else { return currentSnapshot() }
        return nil
    }

    /// Deletes SQLite rows and in-memory rings atomically from the UI's perspective; descriptors stay.
    @discardableResult
    public func clearHistory() async -> Bool {
        guard let store else { return false }
        defer { publishSnapshot() }
        do {
            _ = try store.clearHistory()
            pendingWrites.clear()
            (storeError, series, localEphemeralLastSeen) = (nil, [:], [:])
            (seededSince, truncatedOnSeed, lastEvictedAt, backwardResetAt, lastFailedFlushAt) = (.distantPast, [], nil, nil, nil)
            externalSeriesLastSeen = externalSeriesLastSeen.filter { expectedIntervals[$0.key] != nil }
            return true
        } catch {
            storeError = String(describing: error)
            return false
        }
    }

    public func processes() async -> [ProcessSample]? { isPaused ? nil : await source.sampleProcesses() }

    public func history(for refs: [MetricRef], window: HistoryWindow, now: Date = Date()) async -> ChartReading {
        guard let store else { return ChartReading() }
        let start = now.addingTimeInterval(-window.seconds)
        if let memoryReading = memoryHistoryIfComplete(for: refs, window: window, start: start, now: now) {
            return memoryReading
        }
        storeHistoryQueryCount += 1
        let diskMetadata = Dictionary(
            ((try? store.activeSeries(since: start)) ?? []).filter { $0.firstSeen <= now }.map { ($0.key, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let allKeys = Array(Set(series.keys).union(diskMetadata.keys).union(pendingWrites.samplesBySeries.keys))
        var result: [ChartSeries] = []
        // Preserve caller reference order (stacked/mirrored charts depend on it); sort matches deterministically.
        for ref in refs {
            let keys = AppSnapshot.matching(allKeys, for: ref, hostResource: hostResource, key: { $0 }).sorted(by: SeriesKey.canonicalOrder)
            let matched = keys.compactMap { key -> ChartSeries? in
                let state = series[key], disk = diskMetadata[key]
                guard let descriptor = state?.descriptor ?? disk?.descriptor ?? pendingWrites.descriptors[key.metric] else { return nil }
                let points = mergedPoints(in: store, for: key, from: start, to: now, resolution: window.resolution)
                    .map { ChartPoint(timestamp: $0.timestamp, value: $0.value) }
                if state == nil, points.isEmpty { return nil }
                let base = displays[key.metric] ?? resolvedDisplay(for: descriptor)
                let declaredInterval = expectedIntervals[key] ?? disk?.expectedInterval ?? pendingWrites.expectedIntervals[key]
                let freshness: Freshness
                if let state {
                    freshness = points.isEmpty ? .unavailable(reason: .noData) : SnapshotBuilder.freshness(
                        key: key, points: state.points, unavailable: unavailable, expectedIntervals: expectedIntervals, now: now
                    )
                } else if let last = points.last { freshness = unavailable[key.metric].map { .unavailable(reason: $0) } ?? .aged(lastSeen: last.timestamp) }
                else { return nil }
                let interval = window.resolution.bucketSeconds.map { max(declaredInterval ?? 0, $0) } ?? declaredInterval
                return ChartSeries(key: key, display: SnapshotBuilder.display(for: base, attributes: key.attributes),
                                   points: points, latest: points.last, freshness: freshness, expectedInterval: interval)
            }
            result.append(contentsOf: AppSnapshot.resolve(matched, aggregation: ref.aggregation, now: now))
        }
        return ChartReading(series: result)
    }

    private func memoryHistoryIfComplete(for refs: [MetricRef], window: HistoryWindow, start: Date, now: Date) -> ChartReading? {
        guard window.resolution == .raw, let seededSince, start >= seededSince else { return nil }
        if let lastEvictedAt, start <= lastEvictedAt { return nil }
        if let backwardResetAt, start <= backwardResetAt { return nil }
        let memoryKeys = Array(series.keys)
        let pendingOnlyKeys = pendingWrites.samplesBySeries.keys.filter { series[$0] == nil }
        var matchedByRef: [[SeriesKey]] = []
        matchedByRef.reserveCapacity(refs.count)
        for ref in refs {
            if !pendingOnlyKeys.isEmpty,
               !AppSnapshot.matching(pendingOnlyKeys, for: ref, hostResource: hostResource, key: { $0 }).isEmpty { return nil }
            let keys = AppSnapshot.matching(memoryKeys, for: ref, hostResource: hostResource, key: { $0 }).sorted(by: SeriesKey.canonicalOrder)
            for key in keys {
                guard let state = series[key] else { return nil }
                let coversStart = (!state.ring.isWrapped && state.ring.count < state.ring.capacity && !truncatedOnSeed.contains(key))
                    || (state.ring.first.map { $0.timestamp <= start } ?? false)
                guard coversStart else { return nil }
            }
            matchedByRef.append(keys)
        }
        var result: [ChartSeries] = []
        for (ref, keys) in zip(refs, matchedByRef) {
            let matched = keys.compactMap { key -> ChartSeries? in
                guard let state = series[key] else { return nil }
                let allPoints = state.points
                let points = Self.slicePoints(allPoints, from: start, to: now)
                let base = displays[key.metric] ?? resolvedDisplay(for: state.descriptor)
                let declaredInterval = expectedIntervals[key] ?? pendingWrites.expectedIntervals[key]
                let freshness: Freshness = points.isEmpty ? .unavailable(reason: .noData) : SnapshotBuilder.freshness(
                    key: key, points: allPoints, unavailable: unavailable, expectedIntervals: expectedIntervals, now: now
                )
                return ChartSeries(key: key, display: SnapshotBuilder.display(for: base, attributes: key.attributes),
                                   points: points, latest: points.last, freshness: freshness, expectedInterval: declaredInterval)
            }
            result.append(contentsOf: AppSnapshot.resolve(matched, aggregation: ref.aggregation, now: now))
        }
        return ChartReading(series: result)
    }

    private static func slicePoints(_ points: [ChartPoint], from start: Date, to end: Date) -> [ChartPoint] {
        guard !points.isEmpty, start <= end else { return [] }
        var lo = 0, hi = points.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if points[mid].timestamp < start { lo = mid + 1 } else { hi = mid }
        }
        let lower = lo
        hi = points.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if points[mid].timestamp <= end { lo = mid + 1 } else { hi = mid }
        }
        guard lower < lo else { return [] }
        return lower == 0 && lo == points.count ? points : Array(points[lower..<lo])
    }

    private func mergedPoints(in store: MetricStore, for key: SeriesKey, from start: Date, to end: Date, resolution: Resolution) -> [StoredPoint] {
        let order: [Resolution] = resolution == .raw ? [.raw] : (resolution == .minute ? [.minute, .raw] : [.hour, .minute, .raw])
        var stitched: [StoredPoint] = [], cursor = start
        for candidate in order where cursor <= end {
            let diskPoints = (try? store.series(for: key, from: cursor, to: end, resolution: candidate)) ?? []
            if candidate == .raw {
                let pending = pendingPoints(for: key, from: cursor, to: end)
                if !pending.isEmpty {
                    stitched.append(contentsOf: Self.mergeRawPoints(disk: diskPoints, pending: pending))
                    break
                }
            }
            guard !diskPoints.isEmpty else { continue }
            stitched.append(contentsOf: diskPoints)
            guard let bucket = candidate.bucketSeconds, let last = diskPoints.last else { break }
            cursor = max(cursor, last.timestamp.addingTimeInterval(bucket))
        }
        return stitched
    }

    private func pendingPoints(for key: SeriesKey, from start: Date, to end: Date) -> [StoredPoint] {
        guard start <= end, let samples = pendingWrites.samplesBySeries[key], !samples.isEmpty else { return [] }
        return samples.compactMap { sample in
            guard case .scalar(let value) = sample.value, sample.timestamp >= start, sample.timestamp <= end else { return nil }
            return StoredPoint(timestamp: sample.timestamp, value: value)
        }
    }

    private static func mergeRawPoints(disk: [StoredPoint], pending: [StoredPoint]) -> [StoredPoint] {
        let pendingOrdered = zip(pending, pending.dropFirst()).allSatisfy { $0.0.timestamp < $0.1.timestamp }
        if pendingOrdered {
            if disk.isEmpty { return pending }
            if let lastDisk = disk.last, let firstPending = pending.first, firstPending.timestamp > lastDisk.timestamp {
                return disk + pending
            }
        }
        var byTimestamp: [TimeInterval: StoredPoint] = Dictionary(minimumCapacity: disk.count + pending.count)
        for point in disk { byTimestamp[point.timestamp.timeIntervalSince1970] = point }
        for point in pending { byTimestamp[point.timestamp.timeIntervalSince1970] = point }
        return byTimestamp.values.sorted { $0.timestamp < $1.timestamp }
    }

    func seedHistory() {
        guard let store else { return }
        let now = Date(), since = now.addingTimeInterval(-3_600)
        (seededSince, truncatedOnSeed, lastEvictedAt, backwardResetAt) = (nil, [], nil, nil)
        guard let entries = try? store.recentSeries(since: since, maximumPointsPerSeries: maximumPoints) else { return }
        seededSince = since
        for entry in entries {
            let points = entry.points.map { ChartPoint(timestamp: $0.timestamp, value: $0.value) }
            if entry.points.count >= maximumPoints { truncatedOnSeed.insert(entry.key) }
            series[entry.key] = SeriesState(ring: ReadingRing(capacity: maximumPoints, points: points), descriptor: entry.descriptor)
            (descriptors[entry.key.metric], displays[entry.key.metric]) = (entry.descriptor, resolvedDisplay(for: entry.descriptor))
            if let interval = entry.expectedInterval { expectedIntervals[entry.key] = interval }
            touchExternal(entry.key.metric, series: entry.key, at: points.last?.timestamp ?? now)
            if Self.isLocalEphemeral(entry.key) { localEphemeralLastSeen[entry.key] = now }
        }
        pruneExternalState(now: now)
    }

    private func consume() async {
        for await batch in source.batches {
            if Task.isCancelled { break }
            if let d = batch.details {
                if let network = d.network { applyNetworkDetails(network) }
                (volumeClasses, volumeActivity, diskByteTotals, battery) =
                    (d.volumeClasses ?? volumeClasses, d.volumeActivity ?? volumeActivity, d.diskByteTotals ?? diskByteTotals, d.battery ?? battery)
            }
            if publicIPEnabled, demand.watchesNetworkDetails { schedulePublicIPFetch() }
            ingest(batch)
        }
    }

    private func applyNetworkDetails(_ network: NetworkDetails) {
        let signature = network.connected.map { ConnectedInterfaceSignature(name: $0.name, addresses: $0.addresses) }
        let changed = connectedNetworkSignature.map { $0 != signature } ?? (publicIP?.isEmpty == true && !signature.isEmpty)
        (connectedNetworkSignature, networkDetails) = (signature, network)
        if changed {
            cancelPublicIPFetch()
            publicIPFetchedAt = .distantPast
        }
    }

    func schedulePublicIPFetch(now: Date = Date()) {
        let backoff = (publicIP?.isEmpty == true) ? Self.publicIPUnreachableRetryInterval : Self.publicIPRefreshInterval
        let elapsed = now.timeIntervalSince(publicIPFetchedAt)
        guard publicIPEnabled, publicIPTask == nil, elapsed >= backoff || elapsed < 0 else { return }
        let source = self.source
        let generation = publicIPGeneration
        publicIPTask = Task(priority: .utility) { [weak self] in
            let result = await source.fetchPublicIP()
            guard !Task.isCancelled else { return }
            await self?.didFetchPublicIP(result, generation: generation)
        }
    }

    private func didFetchPublicIP(_ result: PublicIPAddresses?, generation: UInt64) {
        guard generation == publicIPGeneration else { return }
        publicIPTask = nil
        guard publicIPEnabled else { return }
        publicIPFetchedAt = Date()
        guard let result else { return }
        publicIP = result
        if lifecycle == .running { publishSnapshot() } else { revision &+= 1 }
    }

    /// Internal so tests can feed deterministic batches without a live machine.
    func ingest(_ input: SourceBatch, now: Date = Date()) {
        let batch = counterRates.rates(for: input, knownDescriptors: descriptors, now: now)

        for descriptor in batch.descriptors {
            if descriptors[descriptor.identity] != descriptor || displays[descriptor.identity] == nil {
                descriptors[descriptor.identity] = descriptor
                displays[descriptor.identity] = resolvedDisplay(for: descriptor)
            }
            touchExternal(descriptor.identity, at: now)
        }
        for (identity, reason) in batch.unavailable {
            unavailable[identity] = reason
            touchExternal(identity, at: now)
        }
        for (key, interval) in batch.expectedIntervals {
            expectedIntervals[key] = interval
            touchExternal(key.metric, series: key, at: now)
        }
        for sample in batch.samples {
            guard case .scalar(let value) = sample.value, let descriptor = descriptors[sample.series.metric] else { continue }
            let point = ChartPoint(timestamp: sample.timestamp, value: value)
            if let index = series.index(forKey: sample.series) {
                if series.values[index].descriptor != descriptor { series.values[index].descriptor = descriptor }
                let beforeCount = series.values[index].ring.count
                let beforeLatest = series.values[index].latest?.timestamp
                series.values[index].append(point)
                let didBackwardReset = series.values[index].ring.count < beforeCount
                    || (beforeLatest.map { point.timestamp < $0 && series.values[index].latest?.timestamp == point.timestamp } ?? false)
                if didBackwardReset {
                    backwardResetAt = max(backwardResetAt ?? .distantPast, max(now, beforeLatest ?? now))
                }
            } else {
                series[sample.series] = SeriesState(ring: ReadingRing(capacity: maximumPoints, points: [point]), descriptor: descriptor)
            }
            unavailable[sample.series.metric] = nil
            touchExternal(sample.series.metric, series: sample.series, at: now)
            if Self.isLocalEphemeral(sample.series) { localEphemeralLastSeen[sample.series] = now }
        }

        pruneExternalStateIfNeeded(now: now)
        pruneLocalEphemeralIfNeeded(now: now)
        write(batch, now: now)
        publishSnapshot()
    }

    private static func isExternal(_ source: SourceID) -> Bool { source != "local" }

    /// Dynamic local series tied to mountable volumes, hot-plug network interfaces, or transient sensors.
    private static func isLocalEphemeral(_ key: SeriesKey) -> Bool {
        guard !isExternal(key.metric.source) else { return false }
        return key.attributes["mount"] != nil || key.attributes["interface"] != nil || key.attributes["sensor"] != nil
    }

    private func resolvedDisplay(for descriptor: MetricDescriptor) -> MetricDisplay {
        let id = descriptor.identity
        return declaredDisplays[DeclaredMetricKey(source: id.source, name: id.name)]
            ?? BuiltinMetrics.display(for: id.name)
            ?? DisplayDefaults.display(for: descriptor)
    }

    private static func buildDeclaredDisplays(from declarations: [SourceDeclaration]) -> [DeclaredMetricKey: MetricDisplay] {
        Dictionary(declarations.filter(\.isInstallable).flatMap { decl in
            decl.metrics.map { (DeclaredMetricKey(source: decl.source, name: $0.name), $0.display) }
        }, uniquingKeysWith: { _, latest in latest })
    }

    private func touchExternal(_ identity: MetricIdentity, series key: SeriesKey? = nil, at now: Date) {
        guard Self.isExternal(identity.source) else { return }
        if let key { externalSeriesLastSeen[key] = now }
        externalIdentityLastSeen[identity] = now
    }

    private func publishSnapshot() {
        revision &+= 1
        onSnapshot(currentSnapshot())
    }

    private static func clampFutureDates<Key: Hashable>(_ table: inout [Key: Date], to now: Date) {
        for (key, seen) in table where seen > now { table[key] = now }
    }

    private func evictSeries(_ keys: Set<SeriesKey>, from lastSeen: inout [SeriesKey: Date], at now: Date) {
        guard !keys.isEmpty else { return }
        lastEvictedAt = max(lastEvictedAt ?? now, now)
        for key in keys { (series[key], expectedIntervals[key], lastSeen[key]) = (nil, nil, nil) }
    }

    private func pruneLocalEphemeralIfNeeded(now: Date) {
        guard !isPaused, !localEphemeralLastSeen.isEmpty else { return }
        if now < lastLocalPrune {
            Self.clampFutureDates(&localEphemeralLastSeen, to: now)
            return lastLocalPrune = now
        }
        guard now.timeIntervalSince(lastLocalPrune) >= min(30, localEphemeralStaleness) else { return }
        lastLocalPrune = now
        let evicted = Set(localEphemeralLastSeen.compactMap { now.timeIntervalSince($0.value) > localEphemeralStaleness ? $0.key : nil })
        guard !evicted.isEmpty else { return }
        evictSeries(evicted, from: &localEphemeralLastSeen, at: now)
        counterRates.remove(keys: evicted)
    }

    private func pruneExternalStateIfNeeded(now: Date) {
        guard !externalSeriesLastSeen.isEmpty || !externalIdentityLastSeen.isEmpty || counterRates.externalCount > 0 else { return }
        if now < lastExternalPrune {
            Self.clampFutureDates(&externalSeriesLastSeen, to: now)
            Self.clampFutureDates(&externalIdentityLastSeen, to: now)
        }
        let overCap = externalSeriesLastSeen.count > maximumExternalSeries || externalIdentityLastSeen.count > maximumExternalSeries || counterRates.externalCount > maximumExternalSeries
        if overCap || now < lastExternalPrune || now.timeIntervalSince(lastExternalPrune) >= min(60, externalSeriesStaleness) { pruneExternalState(now: now) }
    }

    private func evictionKeys<Key: Hashable>(in table: [Key: Date], now: Date, protected: Set<Key> = [], order: (Key, Key) -> Bool) -> [Key] {
        let candidates = table.filter { !protected.contains($0.key) }
        let stale = candidates.compactMap { now.timeIntervalSince($0.value) > externalSeriesStaleness ? $0.key : nil }
        let liveCount = table.count - stale.count
        guard liveCount > maximumExternalSeries else { return stale }
        return stale + candidates.filter { now.timeIntervalSince($0.value) <= externalSeriesStaleness }
            .sorted { $0.value != $1.value ? $0.value < $1.value : order($0.key, $1.key) }
            .prefix(liveCount - maximumExternalSeries).map(\.key)
    }

    private func pruneExternalState(now: Date) {
        lastExternalPrune = now
        let evictedSeries = Set(evictionKeys(in: externalSeriesLastSeen, now: now, order: SeriesKey.canonicalOrder))
        evictSeries(evictedSeries, from: &externalSeriesLastSeen, at: now)
        counterRates.pruneExternal(now: now, maxAge: externalSeriesStaleness, maxCount: maximumExternalSeries, removedSeries: evictedSeries)

        let liveExternalIdentities = Set((series.keys.map(\.metric) + expectedIntervals.keys.map(\.metric) + counterRates.activeIdentities).filter { Self.isExternal($0.source) })
        let evictedIdentities = evictionKeys(in: externalIdentityLastSeen, now: now, protected: liveExternalIdentities) {
            ($0.source.rawValue, $0.resource.rawValue, $0.name.rawValue) < ($1.source.rawValue, $1.resource.rawValue, $1.name.rawValue)
        }
        for identity in evictedIdentities {
            (descriptors[identity], unavailable[identity], externalIdentityLastSeen[identity]) = (nil, nil, nil)
        }
        let referencedIdentities = Set(descriptors.keys).union(series.keys.map(\.metric))
        displays = displays.filter { !Self.isExternal($0.key.source) || referencedIdentities.contains($0.key) }
    }

    private func registerAndWrite(
        descriptors descriptorsToWrite: [MetricDescriptor], samples: [Sample],
        expectedIntervals: [SeriesKey: TimeInterval], into store: MetricStore
    ) throws {
        for descriptor in descriptorsToWrite {
            let id = descriptor.identity
            if !registeredSources.contains(id.source) {
                try store.register(source: id.source, kind: (id.source == "otlp" ? SourceKind.otlp : source.kind).rawValue)
                registeredSources.insert(id.source)
                storeRegisterCalls += 1
            }
            let resourceKey = ResourceKey(source: id.source, resource: id.resource)
            if !registeredResources.contains(resourceKey) {
                try store.register(resource: id.resource, source: id.source)
                if registeredResources.count >= max(maximumExternalSeries * 2, 4_096) { registeredResources.removeAll(keepingCapacity: true) }
                registeredResources.insert(resourceKey)
                storeRegisterCalls += 1
            }
        }
        _ = try store.write(SampleBatch(descriptors: descriptorsToWrite, samples: samples, expectedIntervals: expectedIntervals))
    }

    private static func shouldRetainPendingWrites(after error: Error) -> Bool {
        guard let storeError = error as? StoreError else { return true }
        switch storeError {
        case .missingDescriptor, .unsupportedInstrument, .unsupportedShape, .invalidData,
             .unknownSource, .unknownResource, .corrupt, .unsupportedSchema:
            return false
        case .sqlite, .closed:
            return true
        }
    }

    @discardableResult
    private func flushPendingWrites(at now: Date = Date()) -> Bool {
        guard let store, !pendingWrites.isEmpty else { return true }
        storeFlushAttempts += 1
        let descriptorsToWrite = Array(pendingWrites.descriptors.values)
        let samples = pendingWrites.samples
        let intervals = pendingWrites.expectedIntervals
        do {
            do {
                try registerAndWrite(descriptors: descriptorsToWrite, samples: samples, expectedIntervals: intervals, into: store)
            } catch StoreError.unknownResource, StoreError.unknownSource {
                (registeredSources, registeredResources) = ([], [])
                try registerAndWrite(descriptors: descriptorsToWrite, samples: samples, expectedIntervals: intervals, into: store)
            }
            pendingWrites.clear()
            lastFailedFlushAt = nil
            storeFlushCalls += 1
            storeError = nil
            return true
        } catch {
            if Self.shouldRetainPendingWrites(after: error) {
                pendingWrites.trim(to: maximumPendingWriteSamples)
                lastFailedFlushAt = now
            } else {
                pendingWrites.clear()
                lastFailedFlushAt = nil
            }
            storeError = String(describing: error)
            return false
        }
    }

    private func write(_ batch: SourceBatch, now: Date) {
        guard let store, !batch.samples.isEmpty else { return }
        let used = Set(batch.samples.map(\.series.metric))
        var batchDescriptors: [MetricDescriptor] = []
        batchDescriptors.reserveCapacity(used.count)
        var seen: Set<MetricIdentity> = []
        for descriptor in batch.descriptors where used.contains(descriptor.identity) {
            if seen.insert(descriptor.identity).inserted { batchDescriptors.append(descriptor) }
        }
        for identity in used where !seen.contains(identity) {
            if let cached = descriptors[identity] { batchDescriptors.append(cached) }
        }
        pendingWrites.clampOldest(to: now)
        pendingWrites.append(descriptors: batchDescriptors, samples: batch.samples, expectedIntervals: batch.expectedIntervals, at: now)

        batchesSinceMaintenance += 1
        if now < lastMaintenanceAt { lastMaintenanceAt = now }
        if let failedAt = lastFailedFlushAt, now < failedAt { lastFailedFlushAt = now }
        let maintenanceDue = batchesSinceMaintenance >= Self.maintenanceBatchThreshold
            && now.timeIntervalSince(lastMaintenanceAt) >= maintenanceInterval
        let retryBackoffActive = lastFailedFlushAt.map { now.timeIntervalSince($0) < failedFlushRetryInterval } ?? false
        let flushDue = maintenanceDue
            || (!retryBackoffActive && (
                writeFlushInterval <= 0
                || pendingWrites.sampleCount >= writeFlushSampleThreshold
                || (pendingWrites.oldestBufferedAt.map { now.timeIntervalSince($0) >= writeFlushInterval } ?? false)
            ))

        if flushDue { _ = flushPendingWrites(at: now) }
        if pendingWrites.sampleCount > maximumPendingWriteSamples { pendingWrites.trim(to: maximumPendingWriteSamples) }
        if maintenanceDue {
            (batchesSinceMaintenance, lastMaintenanceAt, storeMaintenanceCalls) = (0, now, storeMaintenanceCalls + 1)
            do {
                if try store.maintain(now: now, policy: retentionPolicy).resourcesDeleted > 0 { registeredResources.removeAll() }
            } catch { storeError = String(describing: error) }
        }
    }
}

/// Pure translation from visible surface metric references to the collector's `CollectionDemand`.
enum ViewingDemand {
    static func menuBarUsesNetworkStatus(_ layout: SurfaceLayout?) -> Bool {
        layout?.cards.contains { card in
            guard let binding = card.primaryChart, let mode = layout?.menuBarMode(for: card.id),
                  mode == .networkStatus || mode == .wifiStatus || mode == .vpnStatus else { return false }
            return MenuBarModeCatalog.capabilities(for: binding.metrics, descriptors: [:], hasHistory: false).contains(.networkStatus)
        } ?? false
    }

    static func compute(
        menuBar: [MetricRef], menuBarUsesNetworkStatus: Bool = false,
        popup: [MetricRef]?, edgeStrip: [MetricRef], dock: [MetricRef], settingsOpen: Bool
    ) -> CollectionDemand {
        if settingsOpen { return .all }
        let refs = menuBar + edgeStrip + dock + (popup ?? [])
        return CollectionDemand(
            watchesSlowMetrics: SlowMetrics.needed(by: refs),
            watchesNetworkDetails: popup != nil || menuBarUsesNetworkStatus,
            watchesWiFiRadio: popup != nil
        )
    }
}
