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
    private let database: SQLiteDatabase, readDatabase: SQLiteDatabase?
    private let queue = DispatchQueue(label: "com.stat3.metric-store", qos: .utility)
    private let readQueue = DispatchQueue(label: "com.stat3.metric-store.read", qos: .userInitiated)
    private let jsonDecoder = JSONDecoder(), readJSONDecoder = JSONDecoder()
    private let committedSeriesLock = NSLock()
    private var committedSeries: [SeriesKey: CachedSeries] = [:]
    private var registeredSources: [SourceID: CachedSource] = [:], registeredResources: [StoreResourceKey: MetricAttributes] = [:]
    private var metricIDs: [MetricIdentity: CachedMetric] = [:], seriesCache: [SeriesKey: CachedSeries] = [:]
    private var watermarks: [CompactionTier: TimeInterval] = [:], prunedBefore: [CompactionTier: TimeInterval] = [:]
    private var needsWALTruncate = false, needsAutoVacuumUpgrade = false, walPermissionsRestricted = false, lastOptimizeAt: TimeInterval?
    private var maxCachedSeries = defaultMaxCachedSeries, maxCachedMetrics = defaultMaxCachedMetrics
    private var sourceWriteCount = 0, resourceWriteCount = 0, seriesMetadataWriteCount = 0

    public init(path: String) throws {
        self.path = path
        if path != ":memory:" {
            try SQLiteDatabase.rejectSymlinkPath(path)
            let parentURL = URL(fileURLWithPath: path).deletingLastPathComponent()
            let parentExisted = FileManager.default.fileExists(atPath: parentURL.path)
            try FileManager.default.createDirectory(
                at: parentURL, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            if !parentExisted { _ = chmod(parentURL.path, 0o700) }
        }
        var quarantined: String?
        let opened: (SQLiteDatabase, [CompactionTier: TimeInterval], [CompactionTier: TimeInterval], Bool, Bool, TimeInterval?)
        do {
            opened = try Self.openAndInitialize(at: path)
        } catch StoreError.corrupt where path != ":memory:" {
            try SQLiteDatabase.rejectSymlinkPath(path)
            quarantined = try FileQuarantine.quarantine(atPath: path, sidecarSuffixes: Self.sidecarSuffixes)
            opened = try Self.openAndInitialize(at: path)
        }
        quarantinedCorruptPath = quarantined
        (database, watermarks, prunedBefore, needsWALTruncate, needsAutoVacuumUpgrade, lastOptimizeAt) = opened
        if path != ":memory:" {
            do {
                readDatabase = try SQLiteDatabase(path: path, readOnly: true)
            } catch {
                database.close()
                throw error
            }
            SQLiteDatabase.restrictFilePermissions(atPath: path, sidecarSuffixes: Self.sidecarSuffixes)
        } else {
            readDatabase = nil
        }
    }

    public convenience init(url: URL) throws { try self.init(path: url.path) }
    deinit { close() }

    public func close() {
        queue.sync {
            guard database.isOpen else { return }
            if let readDatabase { readQueue.sync { readDatabase.close() } }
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
    func setBusyTimeout(milliseconds: Int32) {
        queue.sync {
            database.setBusyTimeout(milliseconds: milliseconds)
            if let readDatabase { readQueue.sync { readDatabase.setBusyTimeout(milliseconds: milliseconds) } }
        }
    }
    func setVacuumOverride(_ override: (() throws -> Bool)?) { queue.sync { database.vacuumOverride = override } }

    var debugStats: DebugStats {
        queue.sync {
            let readerPrepares = readDatabase.map { db in readQueue.sync { db.prepareCount } } ?? 0
            return DebugStats(
                sourceWriteCount: sourceWriteCount, resourceWriteCount: resourceWriteCount,
                seriesMetadataWriteCount: seriesMetadataWriteCount,
                preparedStatementCount: database.prepareCount + readerPrepares, optimizeCount: database.optimizeCount,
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
            if !seriesUndo.isEmpty {
                let updates = seriesUndo.keys.map { ($0, seriesCache[$0]) }
                committedSeriesLock.withLock {
                    for (key, value) in updates { committedSeries[key] = value }
                }
            }
            if !walPermissionsRestricted && path != ":memory:" {
                SQLiteDatabase.restrictFilePermissions(atPath: path, sidecarSuffixes: Self.sidecarSuffixes)
                walPermissionsRestricted = true
            }
            try? trimCachesIfNeeded()
            return written
        }
    }

    // MARK: - Reading

    public func latest(for key: SeriesKey) throws -> LatestReading? {
        try withReader { db, decoder in
            let resolved: (id: Int64, metadata: SeriesMetadata)?
            if let cached = committedSeriesLock.withLock({ committedSeries[key] }) {
                resolved = try db.queryOne("\(Self.seriesMetadataSelectSQL) WHERE s.id = ?", bindings: [cached.id]) {
                    (cached.id, try self.seriesMetadata(from: $0, cachedState: cached.current, decoder: decoder))
                }
            } else {
                resolved = try db.queryOne(
                    "\(Self.seriesMetadataWithIDSelectSQL) WHERE m.source_id = ? AND m.resource_id = ? AND m.name = ? AND s.attributes_json = ?",
                    bindings: keyBindings(key)
                ) {
                    ($0.int64(at: 0), try self.seriesMetadata(from: $0, offset: 1, cachedState: nil, decoder: decoder))
                }
            }
            guard let (seriesID, metadata) = resolved else { return nil }
            for resolution in Resolution.allCases {
                if let latestPoint = try db.queryOne(resolution.latestSQL, bindings: [seriesID], point) {
                    return LatestReading(point: latestPoint, metadata: metadata)
                }
            }
            return nil
        }
    }

    /// Every series with raw points newer than `since`, oldest point first, for launch ring warm-up.
    public func recentSeries(since: Date, maximumPointsPerSeries: Int = 1_800) throws -> [StoredSeries] {
        try withReader { db, decoder in
            guard maximumPointsPerSeries > 0, let sinceTS = Self.unixTimestamp(since) else { return [] }
            let committed = committedSeriesLock.withLock { committedSeries }
            let candidates = try db.queryAll(Self.recentSeriesSQL, bindings: [Self.seriesFloorTimestamp(for: sinceTS)]) {
                ($0.int64(at: 0), try self.seriesMetadata(from: $0, offset: 1, committed: committed, decoder: decoder))
            }
            let sql = "SELECT ts, value FROM point_raw WHERE series_id = ? AND ts >= ? ORDER BY ts DESC LIMIT ?"
            return try candidates.compactMap { id, meta in
                let points = try db.queryAll(sql, bindings: [id, sinceTS, Int64(maximumPointsPerSeries)], point)
                guard !points.isEmpty else { return nil }
                return StoredSeries(key: meta.key, descriptor: meta.descriptor, points: Array(points.reversed()), expectedInterval: meta.expectedInterval)
            }
        }
    }

    public func series(for key: SeriesKey, from start: Date, to end: Date, resolution: Resolution = .raw) throws -> [StoredPoint] {
        try withReader { db, _ in
            guard let startTS = Self.unixTimestamp(start), let endTS = Self.unixTimestamp(end), startTS <= endTS,
                  let seriesID = try readSeriesID(for: key, in: db) else { return [] }
            return try db.queryAll(resolution.rangeSQL, bindings: [seriesID, startTS, endTS], point)
        }
    }

    /// Every series seen since `since`, across all resolutions, with stored descriptors.
    public func activeSeries(since: Date) throws -> [SeriesMetadata] {
        try withReader { db, decoder in
            guard let sinceTS = Self.unixTimestamp(since) else { return [] }
            let committed = committedSeriesLock.withLock { committedSeries }
            return try db.queryAll(Self.activeSeriesSQL, bindings: [Self.seriesFloorTimestamp(for: sinceTS)]) {
                try self.seriesMetadata(from: $0, committed: committed, decoder: decoder)
            }.filter { $0.lastSeen.timeIntervalSince1970 >= sinceTS }
        }
    }

    public func metadata(for key: SeriesKey) throws -> SeriesMetadata? {
        try withReader { db, decoder in
            if let cached = committedSeriesLock.withLock({ committedSeries[key] }) {
                return try db.queryOne("\(Self.seriesMetadataSelectSQL) WHERE s.id = ?", bindings: [cached.id]) {
                    try self.seriesMetadata(from: $0, cachedState: cached.current, decoder: decoder)
                }
            }
            return try db.queryOne(
                "\(Self.seriesMetadataSelectSQL) WHERE m.source_id = ? AND m.resource_id = ? AND m.name = ? AND s.attributes_json = ?",
                bindings: keyBindings(key)
            ) {
                try self.seriesMetadata(from: $0, cachedState: nil, decoder: decoder)
            }
        }
    }
    public func descriptor(for identity: MetricIdentity) throws -> MetricDescriptor? {
        try withReader { db, _ in
            try db.queryOne(
                "SELECT instrument, temporality, is_monotonic, unit, shape, semantics FROM metric WHERE source_id = ? AND resource_id = ? AND name = ?",
                bindings: identityBindings(identity)
            ) { try self.descriptor(from: $0, identity: identity, offset: 0) }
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
                    let deletedMetrics = try database.queryAll(Self.orphanMetricDeleteSQL, bindings: []) { Self.metricIdentity(from: $0) }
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
                let committedSnapshot = seriesCache
                committedSeriesLock.withLock { committedSeries = committedSnapshot }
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
            try withReaderPaused {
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
                readDatabase?.clearStatementCache()
                let vacuumed = (try? database.vacuumIfUncontended()) ?? false
                if vacuumed && database.autoVacuumMode == SQLiteDatabase.incrementalAutoVacuumMode { needsAutoVacuumUpgrade = false }
                attemptWALTruncate()
                if !vacuumed && path != ":memory:" { needsWALTruncate = true }
                return deleted
            }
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
    private func withReader<T>(_ body: (SQLiteDatabase, JSONDecoder) throws -> T) throws -> T {
        if let readDatabase {
            return try readQueue.sync {
                guard readDatabase.isOpen else { throw StoreError.closed }
                return try body(readDatabase, readJSONDecoder)
            }
        }
        return try queue.sync {
            guard database.isOpen else { throw StoreError.closed }
            return try body(database, jsonDecoder)
        }
    }
    private func withReaderPaused<T>(_ body: () throws -> T) rethrows -> T {
        guard readDatabase != nil else { return try body() }
        return try readQueue.sync(execute: body)
    }
    private func identityBindings(_ identity: MetricIdentity) -> [any SQLiteBindable] { [identity.source.rawValue, identity.resource.rawValue, identity.name.rawValue] }
    private func keyBindings(_ key: SeriesKey) -> [any SQLiteBindable] { identityBindings(key.metric) + [key.attributes.canonicalJSON] }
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
        committedSeriesLock.withLock { committedSeries.removeAll() }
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
            committedSeriesLock.withLock {
                for (key, _) in victims { committedSeries.removeValue(forKey: key) }
            }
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

    private func readSeriesID(for key: SeriesKey, in db: SQLiteDatabase) throws -> Int64? {
        if let cached = committedSeriesLock.withLock({ committedSeries[key] }) { return cached.id }
        return try db.queryOne(Self.seriesIDByKeySQL, bindings: keyBindings(key)) { $0.int64(at: 0) }
    }

    private func decodeCachedSeries(from statement: SQLiteStatement) -> CachedSeries {
        let state = CachedSeries.State(firstSeen: statement.double(at: 1), lastSeen: statement.double(at: 2), expectedInterval: statement.optionalDouble(at: 3))
        return CachedSeries(id: statement.int64(at: 0), current: state, flushed: state)
    }

    private static func metricIdentity(from statement: SQLiteStatement, offset: Int32 = 0) -> MetricIdentity {
        MetricIdentity(source: SourceID(rawValue: statement.string(at: offset)),
                       resource: ResourceID(rawValue: statement.string(at: offset + 1)),
                       name: MetricName(rawValue: statement.string(at: offset + 2)))
    }

    private func seriesMetadata(
        from statement: SQLiteStatement, offset: Int32 = 0,
        committed: [SeriesKey: CachedSeries], decoder: JSONDecoder
    ) throws -> SeriesMetadata {
        try decodeSeriesMetadata(from: statement, offset: offset, decoder: decoder) { committed[$0]?.current }
    }

    private func seriesMetadata(
        from statement: SQLiteStatement, offset: Int32 = 0,
        cachedState: CachedSeries.State?, decoder: JSONDecoder
    ) throws -> SeriesMetadata {
        try decodeSeriesMetadata(from: statement, offset: offset, decoder: decoder) { _ in cachedState }
    }

    private func decodeSeriesMetadata(
        from statement: SQLiteStatement, offset: Int32, decoder: JSONDecoder,
        cachedStateFor: (SeriesKey) -> CachedSeries.State?
    ) throws -> SeriesMetadata {
        let identity = Self.metricIdentity(from: statement, offset: offset)
        let descriptor = try descriptor(from: statement, identity: identity, offset: offset + 3)
        let attributes: MetricAttributes = if let json = statement.text(at: offset + 9), json != "{}" {
            try decoder.decode(MetricAttributes.self, from: Data(json.utf8))
        } else {
            .empty
        }
        let key = SeriesKey(metric: identity, attributes: attributes)
        let cached = cachedStateFor(key)
        return SeriesMetadata(
            key: key, descriptor: descriptor,
            firstSeen: Date(timeIntervalSince1970: min(statement.double(at: offset + 10), cached?.firstSeen ?? .infinity)),
            lastSeen: Date(timeIntervalSince1970: max(statement.double(at: offset + 11), cached?.lastSeen ?? -.infinity)),
            expectedInterval: cached?.expectedInterval ?? statement.optionalDouble(at: offset + 12)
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
