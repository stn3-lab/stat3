import Foundation
import Stat3Charts
import Stat3Model
import Stat3Sources
import Stat3Store

/// Owns the in-memory live series state: bounded rings, incremental canonical key ordering,
/// display metadata, counter-rate differencing, and external/ephemeral eviction.
struct SeriesStateStore {
    private struct DeclaredMetricKey: Hashable { let source: SourceID, name: MetricName }

    let maximumPoints: Int
    let maximumExternalSeries: Int
    let externalSeriesStaleness: TimeInterval
    let localEphemeralStaleness: TimeInterval

    private(set) var series: [SeriesKey: SeriesState] = [:]
    private var sortedSeriesKeys: [SeriesKey] = []
    private var seriesKeysNeedSort = false
    private(set) var descriptors: [MetricIdentity: MetricDescriptor] = [:]
    private(set) var expectedIntervals: [SeriesKey: TimeInterval] = [:]
    private(set) var unavailable: [MetricIdentity: UnavailableReason] = [:]
    private(set) var counterRates = CounterRateDifferencer()
    private(set) var displays: [MetricIdentity: MetricDisplay] = [:]
    private(set) var declarations: [SourceDeclaration]
    private var declaredDisplays: [DeclaredMetricKey: MetricDisplay]

    private var externalSeriesLastSeen: [SeriesKey: Date] = [:]
    private var externalIdentityLastSeen: [MetricIdentity: Date] = [:]
    private var localEphemeralLastSeen: [SeriesKey: Date] = [:]
    private var lastExternalPrune: Date = .distantPast
    private var lastLocalPrune: Date = .distantPast
    private(set) var seededSince: Date?
    private var truncatedOnSeed: Set<SeriesKey> = []
    private var lastEvictedAt: Date?
    private var backwardResetAt: Date?

    init(
        maximumPoints: Int, maximumExternalSeries: Int,
        externalSeriesStaleness: TimeInterval, localEphemeralStaleness: TimeInterval,
        declarations: [SourceDeclaration]
    ) {
        self.maximumPoints = maximumPoints
        self.maximumExternalSeries = maximumExternalSeries
        self.externalSeriesStaleness = externalSeriesStaleness
        self.localEphemeralStaleness = localEphemeralStaleness
        self.declarations = declarations
        self.declaredDisplays = Self.buildDeclaredDisplays(from: declarations)
    }

    @discardableResult
    mutating func setDeclarations(_ newDeclarations: [SourceDeclaration]) -> Bool {
        guard newDeclarations != declarations else { return false }
        declarations = newDeclarations
        declaredDisplays = Self.buildDeclaredDisplays(from: newDeclarations)
        for (identity, descriptor) in descriptors { displays[identity] = resolvedDisplay(for: descriptor) }
        return true
    }

    mutating func resetCounterRates() { counterRates.removeAll() }

    mutating func touchLocalEphemeralOnResume(now: Date) {
        for key in localEphemeralLastSeen.keys { localEphemeralLastSeen[key] = now }
        lastLocalPrune = now
    }

    mutating func clearHistory() {
        series.removeAll()
        sortedSeriesKeys.removeAll()
        seriesKeysNeedSort = false
        localEphemeralLastSeen.removeAll()
        (seededSince, truncatedOnSeed, lastEvictedAt, backwardResetAt) = (.distantPast, [], nil, nil)
        externalSeriesLastSeen = externalSeriesLastSeen.filter { expectedIntervals[$0.key] != nil }
    }

    mutating func seed(from store: MetricStore, now: Date = Date()) {
        let since = now.addingTimeInterval(-3_600)
        (seededSince, truncatedOnSeed, lastEvictedAt, backwardResetAt) = (nil, [], nil, nil)
        guard let entries = try? store.recentSeries(since: since, maximumPointsPerSeries: maximumPoints) else { return }
        seededSince = since
        for entry in entries {
            let points = entry.points.map { ChartPoint(timestamp: $0.timestamp, value: $0.value) }
            if entry.points.count >= maximumPoints { truncatedOnSeed.insert(entry.key) }
            insertSeriesState(SeriesState(ring: ReadingRing(capacity: maximumPoints, points: points), descriptor: entry.descriptor), for: entry.key)
            (descriptors[entry.key.metric], displays[entry.key.metric]) = (entry.descriptor, resolvedDisplay(for: entry.descriptor))
            if let interval = entry.expectedInterval { expectedIntervals[entry.key] = interval }
            touchExternal(entry.key.metric, series: entry.key, at: points.last?.timestamp ?? now)
            if Self.isLocalEphemeral(entry.key) { localEphemeralLastSeen[entry.key] = now }
        }
        pruneExternalState(now: now)
    }

    /// Applies counter-rate conversion, updates rings/metadata, and prunes stale series.
    /// Returns the rate-converted `SourceBatch` ready for persistence.
    mutating func ingest(_ input: SourceBatch, isPaused: Bool, now: Date) -> SourceBatch {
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
                insertSeriesState(SeriesState(ring: ReadingRing(capacity: maximumPoints, points: [point]), descriptor: descriptor), for: sample.series)
            }
            unavailable[sample.series.metric] = nil
            touchExternal(sample.series.metric, series: sample.series, at: now)
            if Self.isLocalEphemeral(sample.series) { localEphemeralLastSeen[sample.series] = now }
        }

        pruneExternalStateIfNeeded(now: now)
        pruneLocalEphemeralIfNeeded(isPaused: isPaused, now: now)
        return batch
    }

    mutating func buildSnapshotSeries(at now: Date) -> (series: [ChartSeries], cadences: [SeriesKey: Cadence]) {
        let orderedKeys = orderedKeys()
        var inferredCadences: [SeriesKey: Cadence] = [:]
        for key in orderedKeys {
            guard let index = series.index(forKey: key) else { continue }
            if series.values[index].needsOrderedPointsCache { series.values[index].cachedPoints() }
            let declared = expectedIntervals[key]
            if declared == nil || (declared.map { !$0.isFinite || $0 <= 0 } ?? true) {
                inferredCadences[key] = series.values[index].resolveCadence(declared: declared)
            }
        }
        let built = SnapshotBuilder.series(
            orderedKeys: orderedKeys, from: series, unavailable: unavailable,
            expectedIntervals: expectedIntervals, displays: displays, at: now
        )
        return (built, inferredCadences)
    }

    mutating func memoryHistoryIfComplete(
        for refs: [MetricRef], window: HistoryWindow, start: Date, now: Date,
        hostResource: ResourceID?, pendingBuffer: PendingWriteBuffer
    ) -> ChartReading? {
        guard window.resolution == .raw, let seededSince, start >= seededSince else { return nil }
        if let lastEvictedAt, start <= lastEvictedAt { return nil }
        if let backwardResetAt, start <= backwardResetAt { return nil }
        let orderedMemoryKeys = orderedKeys()
        let pendingOnlyKeys = pendingBuffer.seriesKeys.filter { series[$0] == nil }
        var matchedByRef: [[SeriesKey]] = []
        matchedByRef.reserveCapacity(refs.count)
        for ref in refs {
            if !pendingOnlyKeys.isEmpty,
               !AppSnapshot.matching(pendingOnlyKeys, for: ref, hostResource: hostResource, key: { $0 }).isEmpty { return nil }
            let keys = AppSnapshot.matching(orderedMemoryKeys, for: ref, hostResource: hostResource, key: { $0 })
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
                let declaredInterval = expectedIntervals[key] ?? pendingBuffer.expectedIntervals[key]
                let freshness: Freshness = points.isEmpty ? .unavailable(reason: .noData) : SnapshotBuilder.freshness(
                    key: key, lastSeen: state.latest?.timestamp,
                    cadence: state.resolvedCadence(declared: expectedIntervals[key]),
                    unavailable: unavailable, now: now
                )
                return ChartSeries(key: key, display: SnapshotBuilder.display(for: base, attributes: key.attributes),
                                   points: points, latest: points.last, freshness: freshness, expectedInterval: declaredInterval)
            }
            result.append(contentsOf: AppSnapshot.resolve(matched, aggregation: ref.aggregation, now: now))
        }
        return ChartReading(series: result)
    }

    func resolvedDisplay(for descriptor: MetricDescriptor) -> MetricDisplay {
        let id = descriptor.identity
        return declaredDisplays[DeclaredMetricKey(source: id.source, name: id.name)]
            ?? BuiltinMetrics.display(for: id.name)
            ?? DisplayDefaults.display(for: descriptor)
    }

    private mutating func insertSeriesState(_ state: SeriesState, for key: SeriesKey) {
        let isNew = series[key] == nil
        series[key] = state
        if isNew {
            sortedSeriesKeys.append(key)
            seriesKeysNeedSort = true
        }
    }

    private mutating func orderedKeys() -> [SeriesKey] {
        if seriesKeysNeedSort {
            sortedSeriesKeys.sort(by: SeriesKey.canonicalOrder)
            seriesKeysNeedSort = false
        }
        return sortedSeriesKeys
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

    private static func isExternal(_ source: SourceID) -> Bool { source != "local" }

    /// Dynamic local series tied to mountable volumes, hot-plug network interfaces, or transient sensors.
    private static func isLocalEphemeral(_ key: SeriesKey) -> Bool {
        guard !isExternal(key.metric.source) else { return false }
        return key.attributes["mount"] != nil || key.attributes["interface"] != nil || key.attributes["sensor"] != nil
    }

    private static func buildDeclaredDisplays(from declarations: [SourceDeclaration]) -> [DeclaredMetricKey: MetricDisplay] {
        Dictionary(declarations.filter(\.isInstallable).flatMap { decl in
            decl.metrics.map { (DeclaredMetricKey(source: decl.source, name: $0.name), $0.display) }
        }, uniquingKeysWith: { _, latest in latest })
    }

    private mutating func touchExternal(_ identity: MetricIdentity, series key: SeriesKey? = nil, at now: Date) {
        guard Self.isExternal(identity.source) else { return }
        if let key { externalSeriesLastSeen[key] = now }
        externalIdentityLastSeen[identity] = now
    }

    private static func clampFutureDates<Key: Hashable>(_ table: inout [Key: Date], to now: Date) {
        for (key, seen) in table where seen > now { table[key] = now }
    }

    private mutating func evictSeries(_ keys: Set<SeriesKey>, at now: Date) {
        guard !keys.isEmpty else { return }
        lastEvictedAt = max(lastEvictedAt ?? now, now)
        for key in keys { (series[key], expectedIntervals[key]) = (nil, nil) }
        sortedSeriesKeys.removeAll { keys.contains($0) }
    }

    private mutating func pruneLocalEphemeralIfNeeded(isPaused: Bool, now: Date) {
        guard !isPaused, !localEphemeralLastSeen.isEmpty else { return }
        if now < lastLocalPrune {
            Self.clampFutureDates(&localEphemeralLastSeen, to: now)
            return lastLocalPrune = now
        }
        guard now.timeIntervalSince(lastLocalPrune) >= min(30, localEphemeralStaleness) else { return }
        lastLocalPrune = now
        let evicted = Set(localEphemeralLastSeen.compactMap { now.timeIntervalSince($0.value) > localEphemeralStaleness ? $0.key : nil })
        guard !evicted.isEmpty else { return }
        evictSeries(evicted, at: now)
        for key in evicted { localEphemeralLastSeen[key] = nil }
        counterRates.remove(keys: evicted)
    }

    private mutating func pruneExternalStateIfNeeded(now: Date) {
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

    private mutating func pruneExternalState(now: Date) {
        lastExternalPrune = now
        let evictedSeries = Set(evictionKeys(in: externalSeriesLastSeen, now: now, order: SeriesKey.canonicalOrder))
        evictSeries(evictedSeries, at: now)
        for key in evictedSeries { externalSeriesLastSeen[key] = nil }
        counterRates.pruneExternal(now: now, maxAge: externalSeriesStaleness, maxCount: maximumExternalSeries, removedSeries: evictedSeries)

        var liveExternalIdentities: Set<MetricIdentity> = []
        for key in series.keys where Self.isExternal(key.metric.source) { liveExternalIdentities.insert(key.metric) }
        for key in expectedIntervals.keys where Self.isExternal(key.metric.source) { liveExternalIdentities.insert(key.metric) }
        for identity in counterRates.activeIdentities where Self.isExternal(identity.source) { liveExternalIdentities.insert(identity) }
        let evictedIdentities = evictionKeys(in: externalIdentityLastSeen, now: now, protected: liveExternalIdentities) {
            ($0.source.rawValue, $0.resource.rawValue, $0.name.rawValue) < ($1.source.rawValue, $1.resource.rawValue, $1.name.rawValue)
        }
        for identity in evictedIdentities {
            (descriptors[identity], unavailable[identity], externalIdentityLastSeen[identity]) = (nil, nil, nil)
        }
        let referencedIdentities = Set(descriptors.keys).union(series.keys.map(\.metric))
        displays = displays.filter { !Self.isExternal($0.key.source) || referencedIdentities.contains($0.key) }
    }
}
