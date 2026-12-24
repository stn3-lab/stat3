import Foundation
import Stat3Model

/// SQLite-backed history. Configuration is not stored here.
///
/// Every stored number is already in its descriptor's unit (gauges as reported, monotonic sums as
/// derived per-second rates). Histograms are rejected with a typed error. All mutable state and
/// SQLite access are strictly confined to a dedicated serial `DispatchQueue`.
public final class MetricStore: @unchecked Sendable {
    public let path: String
    /// Non-nil when initialization quarantined a corrupt database file and recreated a fresh store.
    public let quarantinedCorruptPath: String?

    static let seriesMetadataFlushInterval: TimeInterval = 300, optimizeInterval: TimeInterval = 3_600
    static let incrementalVacuumMinFreelistPages: Int64 = 1_024, incrementalVacuumMinFreelistRatioDivisor: Int64 = 4
    static let defaultMaxCachedSeries = 4_096, defaultMaxCachedMetrics = 1_024
    private static let defaultMaxCachedResources = 1_024, sidecarSuffixes = ["-wal", "-shm"]
    private static let closeBusyTimeoutMs: Int32 = 100, maxSafeTimestamp: TimeInterval = 1e15
    private let database: SQLiteDatabase, queue = DispatchQueue(label: "com.stat3.metric-store", qos: .utility), jsonDecoder = JSONDecoder()
    private var registeredSources: [SourceID: CachedSource] = [:], registeredResources: [StoreResourceKey: MetricAttributes] = [:]
    private var metricIDs: [MetricIdentity: CachedMetric] = [:], seriesCache: [SeriesKey: CachedSeries] = [:]
    private var watermarks: [CompactionTier: TimeInterval] = [:], prunedBefore: [CompactionTier: TimeInterval] = [:]
    private var needsWALTruncate = false, needsAutoVacuumUpgrade = false, lastOptimizeAt: TimeInterval?
    private var maxCachedSeries = defaultMaxCachedSeries, maxCachedMetrics = defaultMaxCachedMetrics
    private var sourceWriteCount = 0, resourceWriteCount = 0, seriesMetadataWriteCount = 0

    public init(path: String) throws {
        self.path = path
        if path != ":memory:" {
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true
            )
        }
        var quarantined: String?
        let opened: (SQLiteDatabase, [CompactionTier: TimeInterval], [CompactionTier: TimeInterval], Bool, Bool, TimeInterval?)
        do {
            opened = try Self.openAndInitialize(at: path)
        } catch StoreError.corrupt where path != ":memory:" {
            quarantined = try FileQuarantine.quarantine(atPath: path, sidecarSuffixes: Self.sidecarSuffixes)
            opened = try Self.openAndInitialize(at: path)
        }
        quarantinedCorruptPath = quarantined
        (database, watermarks, prunedBefore, needsWALTruncate, needsAutoVacuumUpgrade, lastOptimizeAt) = opened
    }

    public convenience init(url: URL) throws { try self.init(path: url.path) }
    deinit { close() }

    public func close() {
        queue.sync {
            guard database.isOpen else { return }
            database.setBusyTimeout(milliseconds: Self.closeBusyTimeoutMs)
            try? flushDirtySeries(seriesCache.values, inTransaction: true)
            _ = try? database.optimize()
            database.clearStatementCache()
            database.checkpointTruncate()
            database.close()
            resetCaches(includeRegistries: true)
        }
    }

    func setCacheLimits(series: Int, metrics: Int) { queue.sync { (maxCachedSeries, maxCachedMetrics) = (series, metrics) } }
    func setBusyTimeout(milliseconds: Int32) { queue.sync { database.setBusyTimeout(milliseconds: milliseconds) } }
    func setVacuumOverride(_ override: (() throws -> Bool)?) { queue.sync { database.vacuumOverride = override } }

    var debugStats: DebugStats {
        queue.sync {
            DebugStats(
                sourceWriteCount: sourceWriteCount, resourceWriteCount: resourceWriteCount,
                seriesMetadataWriteCount: seriesMetadataWriteCount,
                preparedStatementCount: database.prepareCount, optimizeCount: database.optimizeCount,
                autoVacuumMode: database.autoVacuumMode,
                pageCount: database.probeInt64("PRAGMA page_count;"),
                freelistCount: database.probeInt64("PRAGMA freelist_count;"),
                cachedSeriesCount: seriesCache.count, cachedMetricCount: metricIDs.count,
                metricRowCount: Int(database.probeInt64("SELECT COUNT(*) FROM metric")),
                resourceRowCount: Int(database.probeInt64("SELECT COUNT(*) FROM resource")),
                hasPendingWALTruncate: needsWALTruncate, hasPendingAutoVacuumUpgrade: needsAutoVacuumUpgrade,
                compactionWatermarks: .init(raw: watermarks[.rawToMinute], minute: watermarks[.minuteToHour]),
                pruneCutoffs: .init(raw: prunedBefore[.rawToMinute], minute: prunedBefore[.minuteToHour])
            )
        }
    }

    func queryPlan(for sql: String) throws -> [String] {
        try queue.sync { try database.withStatement("EXPLAIN QUERY PLAN \(sql)") { try $0.readAll { $0.text(at: 3) }.compactMap { $0 } } }
    }

    // MARK: - Registration

    public func register(source: SourceID, kind: String, displayName: String? = nil) throws {
        try queue.sync {
            guard source.isValid, !kind.isEmpty else { throw StoreError.invalidData("source id and kind must not be empty") }
            let entry = CachedSource(kind: kind, displayName: displayName)
            guard registeredSources[source] != entry else { return }
            try database.executeCached(
                "INSERT INTO source(id, kind, display_name, created_at) VALUES(?, ?, ?, ?) ON CONFLICT(id) DO UPDATE SET kind = excluded.kind, display_name = excluded.display_name",
                source.rawValue, kind, displayName, Date().timeIntervalSince1970
            )
            registeredSources[source] = entry
            sourceWriteCount += 1
        }
    }

    public func register(resource: ResourceID, source: SourceID, attributes: MetricAttributes = [:]) throws {
        try queue.sync {
            guard resource.isValid, source.isValid else { throw StoreError.invalidData("resource id and source id must not be empty") }
            let key = StoreResourceKey(source: source, resource: resource)
            guard registeredResources[key] != attributes else { return }
            guard try registeredSources[source] != nil || database.exists("SELECT 1 FROM source WHERE id = ?", source.rawValue) else {
                throw StoreError.unknownSource(source)
            }
            let now = Date().timeIntervalSince1970
            try database.executeCached(
                "INSERT INTO resource(source_id, id, attributes_json, first_seen, last_seen) VALUES(?, ?, ?, ?, ?) ON CONFLICT(source_id, id) DO UPDATE SET attributes_json = excluded.attributes_json, last_seen = excluded.last_seen",
                source.rawValue, resource.rawValue, attributes.canonicalJSON, now, now
            )
            if registeredResources.count >= Self.defaultMaxCachedResources { registeredResources.removeAll(keepingCapacity: true) }
            registeredResources[key] = attributes
            resourceWriteCount += 1
        }
    }

    // MARK: - Writing

    @discardableResult
    public func write(_ batch: SampleBatch) throws -> Int {
        try queue.sync {
            var descriptors: [MetricIdentity: MetricDescriptor] = [:]
            for descriptor in batch.descriptors {
                guard descriptor.identity.isValid else { throw StoreError.invalidData("descriptor has an invalid identity") }
                guard descriptor.instrument != .histogram else { throw StoreError.unsupportedInstrument(descriptor.instrument) }
                guard descriptor.shape != .distribution else { throw StoreError.unsupportedShape(descriptor.shape) }
                descriptors[descriptor.identity] = descriptor
            }
            guard batch.expectedIntervals.values.allSatisfy({ $0.isFinite && $0 > 0 }) else {
                throw StoreError.invalidData("expected interval must be finite and positive")
            }

            var tierMinTS: [CompactionTier: TimeInterval] = [:]
            let rawFloor = CompactionTier.rawToMinute.unprunedStart(prunedBefore: prunedBefore[.rawToMinute])
            // Raw writes inside pruned raw buckets skip `.rawToMinute`, so they must not rewind `.minuteToHour` either.
            let minuteFloor = max(rawFloor, CompactionTier.minuteToHour.unprunedStart(prunedBefore: prunedBefore[.minuteToHour]))
            for sample in batch.samples {
                guard descriptors[sample.series.metric] != nil else { throw StoreError.missingDescriptor(sample.series.metric.name) }
                if case .distribution = sample.value { throw StoreError.unsupportedShape(.distribution) }
                guard let ts = Self.unixTimestamp(sample.timestamp, maxMagnitude: Self.maxSafeTimestamp) else {
                    throw StoreError.invalidData("sample timestamp must be finite and within supported range")
                }
                if ts >= rawFloor { tierMinTS[.rawToMinute] = min(tierMinTS[.rawToMinute] ?? ts, ts) }
                if ts >= minuteFloor { tierMinTS[.minuteToHour] = min(tierMinTS[.minuteToHour] ?? ts, ts) }
            }

            // Track only the per-batch delta so caches mutate in place without triggering full CoW.
            let savedWatermarks = watermarks, savedSeriesWrites = seriesMetadataWriteCount
            var metricUndo: [(MetricIdentity, CachedMetric?)] = [], seriesUndo: [SeriesKey: CachedSeries?] = [:]
            let written: Int
            do {
                written = try database.transaction {
                    var batchMetricIDs: [MetricIdentity: Int64] = [:]
                    for descriptor in descriptors.values {
                        metricUndo.append((descriptor.identity, metricIDs[descriptor.identity]))
                        batchMetricIDs[descriptor.identity] = try ensureMetric(descriptor)
                    }
                    var count = 0
                    var seriesToFlush: Set<SeriesKey> = []
                    for sample in batch.samples {
                        guard let metricID = batchMetricIDs[sample.series.metric], case .scalar(let value) = sample.value else { continue }
                        if seriesUndo.index(forKey: sample.series) == nil { seriesUndo[sample.series] = seriesCache[sample.series] }
                        let (seriesID, shouldFlushMeta) = try ensureSeries(
                            sample.series, metricID: metricID,
                            expectedInterval: batch.expectedIntervals[sample.series], at: sample.timestamp
                        )
                        if shouldFlushMeta { seriesToFlush.insert(sample.series) }
                        try database.executeCached("INSERT OR REPLACE INTO point_raw(series_id, ts, value) VALUES(?, ?, ?)",
                                                   seriesID, sample.timestamp.timeIntervalSince1970, value)
                        count += 1
                    }
                    if !seriesToFlush.isEmpty {
                        try flushDirtySeries(seriesToFlush.compactMap { seriesCache[$0] })
                        for key in seriesToFlush { seriesCache[key]?.markFlushed() }
                    }
                    for (tier, minTS) in tierMinTS {
                        guard let current = watermarks[tier] else { continue }
                        let clamped = max(tier.alignedFloor(minTS), tier.unprunedStart(prunedBefore: prunedBefore[tier]))
                        if clamped < current { try saveMeta(clamped, key: tier.spec.metaKey, into: &watermarks, tier: tier) }
                    }
                    return count
                }
            } catch {
                for (identity, previous) in metricUndo.reversed() { metricIDs[identity] = previous }
                for (key, previous) in seriesUndo { seriesCache[key] = previous }
                (watermarks, seriesMetadataWriteCount) = (savedWatermarks, savedSeriesWrites)
                throw error
            }
            try? trimCachesIfNeeded()
            return written
        }
    }

    // MARK: - Reading

    public func latest(for key: SeriesKey) throws -> LatestReading? {
        try queue.sync {
            guard let seriesID = try seriesID(for: key) else { return nil }
            let metadata = try metadata(seriesID: seriesID)
            for resolution in Resolution.allCases {
                if let latestPoint = try database.queryOne(resolution.latestSQL, bindings: [seriesID], point) {
                    return LatestReading(point: latestPoint, metadata: metadata)
                }
            }
            return nil
        }
    }

    /// Every series with raw points newer than `since`, oldest point first, for launch ring warm-up.
    public func recentSeries(since: Date, maximumPointsPerSeries: Int = 1_800) throws -> [StoredSeries] {
        try queue.sync {
            guard database.isOpen else { throw StoreError.closed }
            guard maximumPointsPerSeries > 0, let sinceTS = Self.unixTimestamp(since) else { return [] }
            let ids = try database.queryAll(Self.recentSeriesIDsSQL, bindings: [Self.seriesFloorTimestamp(for: sinceTS)]) { $0.int64(at: 0) }
            let sql = "SELECT ts, value FROM point_raw WHERE series_id = ? AND ts >= ? ORDER BY ts DESC LIMIT ?"
            return try ids.compactMap { id in
                let points = try database.queryAll(sql, bindings: [id, sinceTS, Int64(maximumPointsPerSeries)], point).reversed()
                guard !points.isEmpty else { return nil }
                let meta = try metadata(seriesID: id)
                return StoredSeries(key: meta.key, descriptor: meta.descriptor, points: Array(points), expectedInterval: meta.expectedInterval)
            }
        }
    }

    public func series(for key: SeriesKey, from start: Date, to end: Date, resolution: Resolution = .raw) throws -> [StoredPoint] {
        try queue.sync {
            guard database.isOpen else { throw StoreError.closed }
            guard let startTS = Self.unixTimestamp(start), let endTS = Self.unixTimestamp(end), startTS <= endTS,
                  let seriesID = try seriesID(for: key) else { return [] }
            return try database.queryAll(resolution.rangeSQL, bindings: [seriesID, startTS, endTS], point)
        }
    }

    /// Every series seen since `since`, across all resolutions, with stored descriptors.
    public func activeSeries(since: Date) throws -> [SeriesMetadata] {
        try queue.sync {
            guard database.isOpen else { throw StoreError.closed }
            guard let sinceTS = Self.unixTimestamp(since) else { return [] }
            return try database.queryAll(Self.activeSeriesSQL, bindings: [Self.seriesFloorTimestamp(for: sinceTS)], seriesMetadata)
                .filter { $0.lastSeen.timeIntervalSince1970 >= sinceTS }
        }
    }

    public func metadata(for key: SeriesKey) throws -> SeriesMetadata? { try queue.sync { try seriesID(for: key).map(metadata(seriesID:)) } }
    public func descriptor(for identity: MetricIdentity) throws -> MetricDescriptor? {
        try queue.sync {
            try database.queryOne(
                "SELECT instrument, temporality, is_monotonic, unit, shape, semantics FROM metric WHERE source_id = ? AND resource_id = ? AND name = ?",
                bindings: identityBindings(identity)
            ) { try descriptor(from: $0, identity: identity, offset: 0) }
        }
    }

    // MARK: - Maintenance

    @discardableResult
    public func maintain(now: Date = Date(), policy: RetentionPolicy = RetentionPolicy()) throws -> MaintenanceResult {
        try queue.sync {
            guard let nowTS = Self.unixTimestamp(now, maxMagnitude: Self.maxSafeTimestamp) else {
                throw StoreError.invalidData("maintenance timestamp must be finite and within supported range")
            }
            let durations = [policy.rawWindow, policy.minuteWindow, policy.hourWindow, policy.rawToMinuteDelay, policy.minuteToHourDelay]
            guard durations.allSatisfy({ $0.isFinite && $0 >= 0 && (nowTS - $0).isFinite }) else {
                throw StoreError.invalidData("retention policy windows and delays must be finite and non-negative")
            }
            var nextWatermarks = watermarks, nextPruned = prunedBefore
            let expiryCutoff = nowTS - max(policy.rawWindow, max(policy.minuteWindow, policy.hourWindow))
            let dirtyEntries = seriesCache.filter(\.value.isDirty)
            let savedWriteCount = seriesMetadataWriteCount
            do {
                let (result, deletedSeriesIDs, deletedMetrics, deletedResources) = try database.transaction {
                    try flushDirtySeries(dirtyEntries.values)
                    let (rawToMinute, rawDeleted) = try maintainTier(.rawToMinute, now: nowTS, policy: policy, watermarks: &nextWatermarks, prunedBefore: &nextPruned)
                    let (minuteToHour, minuteDeleted) = try maintainTier(.minuteToHour, now: nowTS, policy: policy, watermarks: &nextWatermarks, prunedBefore: &nextPruned)
                    let hourDeleted = try database.executeCached(Resolution.hour.deleteBeforeSQL, nowTS - policy.hourWindow)
                    let deletedSeriesIDs = Set(try database.queryAll(Self.expiredSeriesDeleteSQL, bindings: [expiryCutoff]) { $0.int64(at: 0) })
                    let deletedMetrics = try database.queryAll(Self.orphanMetricDeleteSQL, bindings: [], Self.metricIdentity)
                    let deletedResources = try Set(deletedMetrics.map { StoreResourceKey(source: $0.source, resource: $0.resource) }).filter {
                        try database.executeCached(Self.orphanResourceDeleteSQL, $0.source.rawValue, $0.resource.rawValue) > 0
                    }
                    let result = MaintenanceResult(rawToMinute: rawToMinute, minuteToHour: minuteToHour, rawDeleted: rawDeleted,
                                                   minuteDeleted: minuteDeleted, hourDeleted: hourDeleted, resourcesDeleted: deletedResources.count)
                    return (result, deletedSeriesIDs, deletedMetrics, deletedResources)
                }

                (watermarks, prunedBefore) = (nextWatermarks, nextPruned)
                for key in dirtyEntries.keys { seriesCache[key]?.markFlushed() }
                if !deletedSeriesIDs.isEmpty || seriesCache.values.contains(where: { $0.current.lastSeen < expiryCutoff }) {
                    seriesCache = seriesCache.filter { !deletedSeriesIDs.contains($0.value.id) && $0.value.current.lastSeen >= expiryCutoff }
                    pruneUnusedMetricIDs()
                }
                for identity in deletedMetrics { metricIDs.removeValue(forKey: identity) }
                for key in deletedResources { registeredResources.removeValue(forKey: key) }
                try? trimCachesIfNeeded()

                let didDelete = result.rawDeleted + result.minuteDeleted + result.hourDeleted > 0
                    || !deletedSeriesIDs.isEmpty || !deletedMetrics.isEmpty || !deletedResources.isEmpty
                if needsAutoVacuumUpgrade, (try? database.ensureIncrementalAutoVacuum()) == true {
                    (needsAutoVacuumUpgrade, needsWALTruncate) = (false, true)
                } else if didDelete, shouldRunIncrementalVacuum() { _ = try? database.incrementalVacuum() }
                if lastOptimizeAt.map({ nowTS - $0 < 0 || nowTS - $0 >= Self.optimizeInterval }) ?? true, (try? database.optimize()) == true {
                    lastOptimizeAt = nowTS
                }
                if needsWALTruncate || didDelete { attemptWALTruncate() } else { database.checkpoint(truncate: false) }
                return result
            } catch {
                seriesMetadataWriteCount = savedWriteCount
                throw error
            }
        }
    }

    /// Deletes every stored history point and best-effort vacuums the file while preserving registries.
    @discardableResult
    public func clearHistory() throws -> Int {
        try queue.sync {
            let deleted = try database.transaction {
                var count = 0
                for resolution in Resolution.allCases { count += try database.executeCached("DELETE FROM \(resolution.tableName)") }
                _ = try database.executeCached("DELETE FROM series")
                for tier in CompactionTier.allCases {
                    try database.executeCached("DELETE FROM meta WHERE key IN (?, ?)", tier.spec.metaKey, tier.spec.pruneKey)
                }
                return count
            }
            resetCaches(includeRegistries: false)
            database.clearStatementCache()
            let vacuumed = (try? database.vacuumIfUncontended()) ?? false
            if vacuumed && database.autoVacuumMode == SQLiteDatabase.incrementalAutoVacuumMode { needsAutoVacuumUpgrade = false }
            attemptWALTruncate()
            if !vacuumed && path != ":memory:" { needsWALTruncate = true }
            return deleted
        }
    }

    /// On-disk size of the database files (including `-wal` and `-shm`), or `nil` when in memory.
    public var fileSize: Int64? { Self.fileSize(atPath: path) }

    /// On-disk size of a SQLite database including `-wal` and `-shm` sidecars, or `nil` when in memory or absent.
    public static func fileSize(atPath path: String) -> Int64? {
        guard path != ":memory:" else { return nil }
        let bytes: (String) -> Int64? = { (try? FileManager.default.attributesOfItem(atPath: $0)[.size] as? NSNumber)?.int64Value }
        guard let mainSize = bytes(path) else { return nil }
        return sidecarSuffixes.reduce(mainSize) { $0 + (bytes(path + $1) ?? 0) }
    }

    // MARK: - Helpers

    private static func seriesFloorTimestamp(for sinceTS: TimeInterval) -> TimeInterval {
        let adjusted = sinceTS - seriesMetadataFlushInterval
        return adjusted.isFinite ? adjusted : sinceTS
    }
    private static func unixTimestamp(_ date: Date, maxMagnitude: TimeInterval? = nil) -> TimeInterval? {
        let ts = date.timeIntervalSince1970
        guard date.timeIntervalSinceReferenceDate.isFinite, ts.isFinite else { return nil }
        return maxMagnitude.map { abs(ts) <= $0 } ?? true ? ts : nil
    }
    private func identityBindings(_ identity: MetricIdentity) -> [any SQLiteBindable] { [identity.source.rawValue, identity.resource.rawValue, identity.name.rawValue] }
    private func queryRequired<T>(_ sql: String, bindings: [any SQLiteBindable], missing: String, _ map: (SQLiteStatement) throws -> T) throws -> T {
        guard let value = try database.queryOne(sql, bindings: bindings, map) else { throw StoreError.invalidData(missing) }
        return value
    }
    private func shouldRunIncrementalVacuum() -> Bool {
        let freelist = database.probeInt64("PRAGMA freelist_count;")
        guard freelist > 0 else { return false }
        if freelist >= Self.incrementalVacuumMinFreelistPages { return true }
        let pages = database.probeInt64("PRAGMA page_count;")
        return pages > 0 && freelist * Self.incrementalVacuumMinFreelistRatioDivisor >= pages
    }
    private func attemptWALTruncate() {
        guard path != ":memory:" else { return needsWALTruncate = false }
        let checkpoint = database.checkpointTruncate()
        needsWALTruncate = checkpoint.busy || !checkpoint.isTruncated
    }
    private func resetCaches(includeRegistries: Bool) {
        if includeRegistries {
            (registeredSources, registeredResources) = ([:], [:])
            (needsWALTruncate, needsAutoVacuumUpgrade, lastOptimizeAt) = (false, false, nil)
        }
        (metricIDs, seriesCache, watermarks, prunedBefore) = ([:], [:], [:], [:])
    }
    private func saveMeta(_ value: TimeInterval, key: String, into map: inout [CompactionTier: TimeInterval], tier: CompactionTier) throws {
        guard value.isFinite else { throw StoreError.invalidData("meta timestamp must be finite") }
        try database.executeCached("INSERT OR REPLACE INTO meta(key, value) VALUES(?, ?)", key, String(value == 0 ? 0 : value))
        map[tier] = value
    }
    private func advanceCutoff(
        _ next: TimeInterval, key: String, into map: inout [CompactionTier: TimeInterval],
        tier: CompactionTier, beforeSave: (TimeInterval?) throws -> Void = { _ in }
    ) throws {
        guard map[tier].map({ next > $0 }) ?? true else { return }
        try beforeSave(map[tier])
        try saveMeta(next, key: key, into: &map, tier: tier)
    }
    private func maintainTier(
        _ tier: CompactionTier, now: TimeInterval, policy: RetentionPolicy,
        watermarks: inout [CompactionTier: TimeInterval], prunedBefore: inout [CompactionTier: TimeInterval]
    ) throws -> (rolledUp: Int, deleted: Int) {
        let s = tier.spec, target = tier.alignedFloor(now - tier.delay(in: policy))
        var rolledUp = 0
        try advanceCutoff(target, key: s.metaKey, into: &watermarks, tier: tier) { previous in
            let start = max(previous ?? -Double.greatestFiniteMagnitude, tier.unprunedStart(prunedBefore: prunedBefore[tier]))
            if start < target {
                rolledUp = try database.executeCached(Self.rollupSQL(from: s.source, to: s.target, bucket: s.bucket), start, target)
            }
        }
        let pruneCutoff = now - tier.window(in: policy)
        let deleted = try database.executeCached(s.source.deleteBeforeSQL, pruneCutoff)
        try advanceCutoff(pruneCutoff, key: s.pruneKey, into: &prunedBefore, tier: tier)
        return (rolledUp, deleted)
    }
    private func flushDirtySeries(_ entries: some Sequence<CachedSeries>, inTransaction: Bool = false) throws {
        let dirty = entries.filter(\.isDirty)
        guard !dirty.isEmpty else { return }
        let work = {
            for entry in dirty {
                try self.database.executeCached(
                    "UPDATE series SET first_seen = MIN(first_seen, ?), last_seen = MAX(last_seen, ?), expected_interval = COALESCE(?, expected_interval) WHERE id = ?",
                    entry.current.firstSeen, entry.current.lastSeen, entry.current.expectedInterval, entry.id
                )
                self.seriesMetadataWriteCount += 1
            }
        }
        if inTransaction { try database.transaction(work) } else { try work() }
    }
    private func pruneUnusedMetricIDs() {
        let activeMetrics = Set(seriesCache.keys.map(\.metric))
        metricIDs = metricIDs.filter { activeMetrics.contains($0.key) }
    }
    private func trimCachesIfNeeded() throws {
        let seriesLimit = max(maxCachedSeries, 1), metricLimit = max(maxCachedMetrics, 1)
        if seriesCache.count > seriesLimit {
            let victims = seriesCache.sorted { $0.value.current.lastSeen < $1.value.current.lastSeen }
                .prefix(seriesCache.count - max(1, (seriesLimit * 3) / 4))
            try flushDirtySeries(victims.map(\.value), inTransaction: true)
            for (key, _) in victims { seriesCache.removeValue(forKey: key) }
        }
        if metricIDs.count > metricLimit {
            pruneUnusedMetricIDs()
            for key in metricIDs.keys.prefix(max(0, metricIDs.count - metricLimit)) { metricIDs.removeValue(forKey: key) }
        }
    }

    private func ensureMetric(_ descriptor: MetricDescriptor) throws -> Int64 {
        let identity = descriptor.identity
        if let cached = metricIDs[identity], cached.descriptor == descriptor { return cached.id }
        guard try registeredResources[StoreResourceKey(source: identity.source, resource: identity.resource)] != nil
            || database.exists("SELECT 1 FROM resource WHERE source_id = ? AND id = ?", identity.source.rawValue, identity.resource.rawValue) else {
            throw StoreError.unknownResource(identity.source, identity.resource)
        }
        let bindings = identityBindings(identity) + [
            descriptor.instrument.rawValue, descriptor.temporality.rawValue, Int64(descriptor.isMonotonic ? 1 : 0),
            descriptor.unit.ucum, descriptor.shape.rawValue, descriptor.semantics.rawValue,
        ]
        let sql = "INSERT INTO metric(source_id, resource_id, name, instrument, temporality, is_monotonic, unit, shape, semantics) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(source_id, resource_id, name) DO UPDATE SET instrument = excluded.instrument, temporality = excluded.temporality, is_monotonic = excluded.is_monotonic, unit = excluded.unit, shape = excluded.shape, semantics = excluded.semantics RETURNING id"
        let id = try queryRequired(sql, bindings: bindings, missing: "metric insert did not produce an id") { $0.int64(at: 0) }
        metricIDs[identity] = CachedMetric(id: id, descriptor: descriptor)
        return id
    }

    private func ensureSeries(_ key: SeriesKey, metricID: Int64, expectedInterval: TimeInterval?, at timestamp: Date) throws -> (id: Int64, shouldFlush: Bool) {
        let ts = timestamp.timeIntervalSince1970
        if var cached = seriesCache[key] {
            let shouldFlush = cached.record(timestamp: ts, expectedInterval: expectedInterval, flushInterval: Self.seriesMetadataFlushInterval)
            seriesCache[key] = cached
            return (cached.id, shouldFlush)
        }
        let sql = "INSERT INTO series(metric_id, attributes_json, first_seen, last_seen, expected_interval) VALUES(?, ?, ?, ?, ?) ON CONFLICT(metric_id, attributes_json) DO UPDATE SET first_seen = MIN(series.first_seen, excluded.first_seen), last_seen = MAX(series.last_seen, excluded.last_seen), expected_interval = COALESCE(excluded.expected_interval, series.expected_interval) RETURNING id, first_seen, last_seen, expected_interval"
        let entry = try queryRequired(sql, bindings: [metricID, key.attributes.canonicalJSON, ts, ts, expectedInterval],
                                      missing: "series insert did not produce an id", decodeCachedSeries)
        seriesMetadataWriteCount += 1
        seriesCache[key] = entry
        return (entry.id, false)
    }

    private func seriesID(for key: SeriesKey) throws -> Int64? {
        if let cached = seriesCache[key] { return cached.id }
        let metricLimit = max(maxCachedMetrics, 1), seriesLimit = max(maxCachedSeries, 1)
        let metricID: Int64
        if let cached = metricIDs[key.metric] {
            metricID = cached.id
        } else {
            guard let id = try database.queryOne("SELECT id FROM metric WHERE source_id = ? AND resource_id = ? AND name = ?",
                                                 bindings: identityBindings(key.metric), { $0.int64(at: 0) }) else { return nil }
            if metricIDs.count >= metricLimit { pruneUnusedMetricIDs() }
            if metricIDs.count < metricLimit { metricIDs[key.metric] = CachedMetric(id: id, descriptor: nil) }
            metricID = id
        }
        let entry = try database.queryOne(
            "SELECT id, first_seen, last_seen, expected_interval FROM series WHERE metric_id = ? AND attributes_json = ?",
            bindings: [metricID, key.attributes.canonicalJSON], decodeCachedSeries
        )
        if let entry, seriesCache.count < seriesLimit { seriesCache[key] = entry }
        return entry?.id
    }

    private func decodeCachedSeries(from statement: SQLiteStatement) -> CachedSeries {
        let state = CachedSeries.State(firstSeen: statement.double(at: 1), lastSeen: statement.double(at: 2), expectedInterval: statement.optionalDouble(at: 3))
        return CachedSeries(id: statement.int64(at: 0), current: state, flushed: state)
    }

    private static func metricIdentity(from statement: SQLiteStatement) -> MetricIdentity { MetricIdentity(source: SourceID(rawValue: statement.string(at: 0)), resource: ResourceID(rawValue: statement.string(at: 1)), name: MetricName(rawValue: statement.string(at: 2))) }

    private func metadata(seriesID: Int64) throws -> SeriesMetadata {
        try queryRequired("\(Self.seriesMetadataSelectSQL) WHERE s.id = ?", bindings: [seriesID], missing: "missing series metadata", seriesMetadata)
    }

    private func seriesMetadata(from statement: SQLiteStatement) throws -> SeriesMetadata {
        let identity = Self.metricIdentity(from: statement)
        let descriptor = try descriptor(from: statement, identity: identity, offset: 3)
        let attributes = try jsonDecoder.decode(MetricAttributes.self, from: Data((statement.text(at: 9) ?? "{}").utf8))
        let key = SeriesKey(metric: identity, attributes: attributes)
        let cached = seriesCache[key]?.current
        return SeriesMetadata(
            key: key, descriptor: descriptor,
            firstSeen: Date(timeIntervalSince1970: min(statement.double(at: 10), cached?.firstSeen ?? .infinity)),
            lastSeen: Date(timeIntervalSince1970: max(statement.double(at: 11), cached?.lastSeen ?? -.infinity)),
            expectedInterval: cached?.expectedInterval ?? statement.optionalDouble(at: 12)
        )
    }

    private func point(from statement: SQLiteStatement) -> StoredPoint { StoredPoint(timestamp: Date(timeIntervalSince1970: statement.double(at: 0)), value: statement.double(at: 1)) }

    private func descriptor(from statement: SQLiteStatement, identity: MetricIdentity, offset: Int32) throws -> MetricDescriptor {
        guard let instrument = Instrument(rawValue: statement.string(at: offset)),
              let temporality = Temporality(rawValue: statement.string(at: offset + 1)),
              let unit = try? MetricUnit(statement.string(at: offset + 3)),
              let shape = MetricShape(rawValue: statement.string(at: offset + 4)),
              let semantics = MetricSemantics(rawValue: statement.string(at: offset + 5)) else {
            throw StoreError.invalidData("invalid metric descriptor in the database")
        }
        return try MetricDescriptor(
            identity: identity, instrument: instrument, temporality: temporality,
            isMonotonic: statement.int64(at: offset + 2) != 0, unit: unit, shape: shape, semantics: semantics
        )
    }
}
