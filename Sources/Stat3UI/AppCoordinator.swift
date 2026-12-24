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
    private nonisolated let retentionPolicy: RetentionPolicy

    private enum Lifecycle { case idle, starting, running, stopped }

    private var lifecycle: Lifecycle = .idle
    private(set) var store: MetricStore?, task: Task<Void, Never>?
    private var seriesStore: SeriesStateStore
    private var writeCoordinator: WriteFlushCoordinator
    private var publicIPScheduler = PublicIPRefreshScheduler()
    private var storeError: String?
    private(set) var sourceStartError: String?
    private var networkDetails: NetworkDetails?, diskByteTotals: DiskByteTotals?, battery: BatteryStatus?
    private var volumeClasses: [String: VolumeClass] = [:], volumeActivity: [String: VolumeActivity] = [:]
    private var isPaused = false, demand = CollectionDemand.all, revision: UInt64 = 0, lastSnapshot: AppSnapshot?
    private(set) var storeHistoryQueryCount = 0

    var descriptors: [MetricIdentity: MetricDescriptor] { seriesStore.descriptors }
    var expectedIntervals: [SeriesKey: TimeInterval] { seriesStore.expectedIntervals }
    var counterRates: CounterRateDifferencer { seriesStore.counterRates }
    var displays: [MetricIdentity: MetricDisplay] { seriesStore.displays }
    var seededSince: Date? { seriesStore.seededSince }
    var pendingWriteSampleCount: Int { writeCoordinator.pendingWriteSampleCount }
    var storeRegisterCalls: Int { writeCoordinator.storeRegisterCalls }
    var storeFlushCalls: Int { writeCoordinator.storeFlushCalls }
    var storeFlushAttempts: Int { writeCoordinator.storeFlushAttempts }
    var storeMaintenanceCalls: Int { writeCoordinator.storeMaintenanceCalls }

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
        let safeMaxExternal = max(maximumExternalSeries, 1)
        let safeMaintenanceInterval = maintenanceInterval.isFinite ? max(maintenanceInterval, 0) : Self.defaultMaintenanceInterval
        let safeFlushInterval = writeFlushInterval.isFinite ? max(writeFlushInterval, 0) : Self.defaultWriteFlushInterval
        let safeThreshold = max(writeFlushSampleThreshold, 1)
        let defaultCap = max(Self.defaultMaximumPendingWriteSamples, safeThreshold)
        let resolvedDeclarations = declarations ?? ConfigurationStore(directory: directory).loadDeclarations().declarations
        self.seriesStore = SeriesStateStore(
            maximumPoints: max(maximumPoints, 2),
            maximumExternalSeries: safeMaxExternal,
            externalSeriesStaleness: max(externalSeriesStaleness, 1),
            localEphemeralStaleness: max(localEphemeralStaleness, 1),
            declarations: resolvedDeclarations
        )
        self.writeCoordinator = WriteFlushCoordinator(
            maintenanceInterval: safeMaintenanceInterval,
            writeFlushInterval: safeFlushInterval,
            writeFlushSampleThreshold: safeThreshold,
            maximumPendingWriteSamples: max(maximumPendingWriteSamples ?? defaultCap, 1),
            maximumExternalSeries: safeMaxExternal,
            retentionPolicy: retentionPolicy,
            defaultSourceKind: source.kind
        )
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
        if lifecycle == .running, publicIPScheduler.isEnabled, self.demand.watchesNetworkDetails { schedulePublicIPFetch() }
    }

    public func stop() async {
        lifecycle = .stopped
        task?.cancel()
        task = nil
        publicIPScheduler.cancel()
        seriesStore.resetCounterRates()
        await tearDownSourceAndStore()
    }

    private func tearDownSourceAndStore() async {
        otlpReceiver?.onListenerStateChange = nil
        await source.stop()
        if let store { _ = writeCoordinator.flush(into: store, storeError: &storeError) }
        store?.close()
        writeCoordinator.clearAllState()
        store = nil
    }

    /// Flushes any buffered samples to SQLite immediately.
    @discardableResult
    public func flush() -> Bool {
        guard let store else { return false }
        return writeCoordinator.flush(into: store, storeError: &storeError)
    }

    /// Publishes a fresh snapshot immediately when an attached OTLP listener transitions state,
    /// even while local collection is paused.
    public func publishListenerStateChange() { if lifecycle == .running { publishSnapshot() } }

    public func setPaused(_ paused: Bool, now: Date = Date()) async {
        let wasPaused = isPaused
        isPaused = paused
        if wasPaused, !paused { seriesStore.touchLocalEphemeralOnResume(now: now) }
        await source.setPaused(paused)
        if paused, let store { _ = writeCoordinator.flush(into: store, storeError: &storeError) }
    }

    public func setFrequencyMonitored(_ monitored: Bool) async { await source.setMonitoringFrequency(monitored) }

    public func setDeclarations(_ newDeclarations: [SourceDeclaration]) {
        guard seriesStore.setDeclarations(newDeclarations) else { return }
        if lifecycle == .running { publishSnapshot() } else { revision &+= 1 }
    }

    public func setPublicIPEnabled(_ enabled: Bool) async {
        publicIPScheduler.setEnabled(enabled)
        guard lifecycle == .running else {
            if !enabled { revision &+= 1 }
            return
        }
        publishSnapshot()
        if enabled { schedulePublicIPFetch() }
    }

    public func currentSnapshot() -> AppSnapshot {
        let now = Date()
        let (builtSeries, inferredCadences) = seriesStore.buildSnapshotSeries(at: now)
        let snapshot = AppSnapshot(
            series: builtSeries, descriptors: seriesStore.descriptors, unavailable: seriesStore.unavailable,
            hostResource: hostResource, storeError: storeError, network: networkDetails,
            sourceHealth: source.healthBySource, otlpListener: source.listenerState,
            declarations: seriesStore.declarations, volumeClasses: volumeClasses, volumeActivity: volumeActivity,
            diskByteTotals: diskByteTotals, publicIP: publicIPScheduler.addresses, bootTime: bootTime,
            battery: battery, generatedAt: now, revision: revision
        ).withCachedCadences(inferredCadences)
        lastSnapshot = snapshot
        return snapshot
    }

    /// Returns `nil` when `revision`, live non-revision fields, and freshness deadlines are unchanged.
    public func currentSnapshot(ifChangedSince revision: UInt64) -> AppSnapshot? {
        guard revision == self.revision, let s = lastSnapshot, s.revision == revision,
              s.hostResource == hostResource, s.storeError == storeError, s.network == networkDetails,
              s.volumeClasses == volumeClasses, s.volumeActivity == volumeActivity,
              s.diskByteTotals == diskByteTotals, s.publicIP == publicIPScheduler.addresses, s.bootTime == bootTime,
              s.battery == battery, s.sourceHealth == source.healthBySource, s.otlpListener == source.listenerState,
              s.declarations == seriesStore.declarations, !SnapshotBuilder.needsRefresh(s, at: Date()) else { return currentSnapshot() }
        return nil
    }

    /// Deletes SQLite rows and in-memory rings atomically from the UI's perspective; descriptors stay.
    @discardableResult
    public func clearHistory() async -> Bool {
        guard let store else { return false }
        defer { publishSnapshot() }
        do {
            _ = try store.clearHistory()
            writeCoordinator.clearBuffer()
            seriesStore.clearHistory()
            storeError = nil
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
        let pendingBuffer = writeCoordinator.buffer
        if let memoryReading = seriesStore.memoryHistoryIfComplete(
            for: refs, window: window, start: start, now: now,
            hostResource: hostResource, pendingBuffer: pendingBuffer
        ) {
            return memoryReading
        }
        storeHistoryQueryCount += 1
        let diskMetadata = Dictionary(
            ((try? store.activeSeries(since: start)) ?? []).filter { $0.firstSeen <= now }.map { ($0.key, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let allKeys = Array(Set(seriesStore.series.keys).union(diskMetadata.keys).union(pendingBuffer.seriesKeys))
        var result: [ChartSeries] = []
        // Preserve caller reference order (stacked/mirrored charts depend on it); sort matches deterministically.
        for ref in refs {
            let keys = AppSnapshot.matching(allKeys, for: ref, hostResource: hostResource, key: { $0 }).sorted(by: SeriesKey.canonicalOrder)
            let matched = keys.compactMap { key -> ChartSeries? in
                let state = seriesStore.series[key], disk = diskMetadata[key]
                guard let descriptor = state?.descriptor ?? disk?.descriptor ?? pendingBuffer.descriptors[key.metric] else { return nil }
                let points = writeCoordinator.mergedPoints(in: store, for: key, from: start, to: now, resolution: window.resolution)
                    .map { ChartPoint(timestamp: $0.timestamp, value: $0.value) }
                if state == nil, points.isEmpty { return nil }
                let base = seriesStore.displays[key.metric] ?? seriesStore.resolvedDisplay(for: descriptor)
                let declaredInterval = seriesStore.expectedIntervals[key] ?? disk?.expectedInterval ?? pendingBuffer.expectedIntervals[key]
                let freshness: Freshness
                if let state {
                    freshness = points.isEmpty ? .unavailable(reason: .noData) : SnapshotBuilder.freshness(
                        key: key, lastSeen: state.latest?.timestamp,
                        cadence: state.resolvedCadence(declared: seriesStore.expectedIntervals[key]),
                        unavailable: seriesStore.unavailable, now: now
                    )
                } else if let last = points.last {
                    freshness = seriesStore.unavailable[key.metric].map { .unavailable(reason: $0) } ?? .aged(lastSeen: last.timestamp)
                } else { return nil }
                let interval = window.resolution.bucketSeconds.map { max(declaredInterval ?? 0, $0) } ?? declaredInterval
                return ChartSeries(key: key, display: SnapshotBuilder.display(for: base, attributes: key.attributes),
                                   points: points, latest: points.last, freshness: freshness, expectedInterval: interval)
            }
            result.append(contentsOf: AppSnapshot.resolve(matched, aggregation: ref.aggregation, now: now))
        }
        return ChartReading(series: result)
    }

    func seedHistory() {
        guard let store else { return }
        seriesStore.seed(from: store)
    }

    private func consume() async {
        for await batch in source.batches {
            if Task.isCancelled { break }
            if let d = batch.details {
                if let network = d.network {
                    networkDetails = network
                    publicIPScheduler.handleNetworkChange(network)
                }
                (volumeClasses, volumeActivity, diskByteTotals, battery) =
                    (d.volumeClasses ?? volumeClasses, d.volumeActivity ?? volumeActivity, d.diskByteTotals ?? diskByteTotals, d.battery ?? battery)
            }
            if publicIPScheduler.isEnabled, demand.watchesNetworkDetails { schedulePublicIPFetch() }
            ingest(batch)
        }
    }

    func schedulePublicIPFetch(now: Date = Date()) {
        publicIPScheduler.scheduleIfNeeded(source: source, now: now) { [weak self] result, generation in
            await self?.didFetchPublicIP(result, generation: generation)
        }
    }

    private func didFetchPublicIP(_ result: PublicIPAddresses?, generation: UInt64) {
        guard publicIPScheduler.didFinishFetch(result, generation: generation) else { return }
        if lifecycle == .running { publishSnapshot() } else { revision &+= 1 }
    }

    /// Internal so tests can feed deterministic batches without a live machine.
    func ingest(_ input: SourceBatch, now: Date = Date()) {
        let batch = seriesStore.ingest(input, isPaused: isPaused, now: now)
        if let store {
            writeCoordinator.enqueueAndFlushIfNeeded(
                batch, knownDescriptors: seriesStore.descriptors, into: store, now: now, storeError: &storeError
            )
        }
        publishSnapshot()
    }

    private func publishSnapshot() {
        revision &+= 1
        onSnapshot(currentSnapshot())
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
