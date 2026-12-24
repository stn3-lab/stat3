import Foundation
import Stat3Model

public struct SampleBatch: Sendable {
    public let descriptors: [MetricDescriptor], samples: [Sample], expectedIntervals: [SeriesKey: TimeInterval]
    public init(descriptors: [MetricDescriptor], samples: [Sample], expectedIntervals: [SeriesKey: TimeInterval] = [:]) {
        (self.descriptors, self.samples, self.expectedIntervals) = (descriptors, samples, expectedIntervals)
    }
}

public struct StoredPoint: Hashable, Sendable {
    public let timestamp: Date, value: Double
    public init(timestamp: Date, value: Double) { (self.timestamp, self.value) = (timestamp, value) }
}

public struct SeriesMetadata: Hashable, Sendable {
    public let key: SeriesKey, descriptor: MetricDescriptor, firstSeen: Date, lastSeen: Date, expectedInterval: TimeInterval?
    public init(key: SeriesKey, descriptor: MetricDescriptor, firstSeen: Date, lastSeen: Date, expectedInterval: TimeInterval?) {
        (self.key, self.descriptor, self.firstSeen, self.lastSeen, self.expectedInterval) =
            (key, descriptor, firstSeen, lastSeen, expectedInterval)
    }
}

/// A series as it sits on disk: enough to refill an in-memory ring after launch.
public struct StoredSeries: Hashable, Sendable {
    public let key: SeriesKey, descriptor: MetricDescriptor, points: [StoredPoint], expectedInterval: TimeInterval?
    public init(key: SeriesKey, descriptor: MetricDescriptor, points: [StoredPoint], expectedInterval: TimeInterval?) {
        (self.key, self.descriptor, self.points, self.expectedInterval) = (key, descriptor, points, expectedInterval)
    }
}

public struct LatestReading: Hashable, Sendable {
    public let point: StoredPoint, metadata: SeriesMetadata
    public init(point: StoredPoint, metadata: SeriesMetadata) { (self.point, self.metadata) = (point, metadata) }
}

public enum Resolution: String, CaseIterable, Codable, Sendable {
    case raw, minute, hour

    /// Nominal bucket width for compacted tiers, or `nil` for uncompacted raw samples.
    public var bucketSeconds: TimeInterval? { self == .raw ? nil : (self == .minute ? 60 : 3_600) }
    var tableName: String { "point_\(rawValue)" }
    var latestSQL: String { "SELECT ts, value FROM \(tableName) WHERE series_id = ? ORDER BY ts DESC LIMIT 1" }
    var rangeSQL: String { "SELECT ts, value FROM \(tableName) WHERE series_id = ? AND ts >= ? AND ts <= ? ORDER BY ts" }
    var deleteBeforeSQL: String { "DELETE FROM \(tableName) WHERE ts < ?" }
}

public struct RetentionPolicy: Hashable, Sendable {
    public var rawWindow, minuteWindow, hourWindow, rawToMinuteDelay, minuteToHourDelay: TimeInterval

    public init(
        rawWindow: TimeInterval = 3_600, minuteWindow: TimeInterval = 86_400, hourWindow: TimeInterval = 7 * 86_400,
        rawToMinuteDelay: TimeInterval = 120, minuteToHourDelay: TimeInterval = 2 * 3_600
    ) {
        (self.rawWindow, self.minuteWindow, self.hourWindow, self.rawToMinuteDelay, self.minuteToHourDelay) =
            (rawWindow, minuteWindow, hourWindow, rawToMinuteDelay, minuteToHourDelay)
    }

    public func window(for resolution: Resolution) -> TimeInterval { resolution == .raw ? rawWindow : (resolution == .minute ? minuteWindow : hourWindow) }
}

public struct MaintenanceResult: Hashable, Sendable {
    public var rawToMinute = 0, minuteToHour = 0, rawDeleted = 0, minuteDeleted = 0, hourDeleted = 0
    public let resourcesDeleted: Int

    public init(rawToMinute: Int = 0, minuteToHour: Int = 0, rawDeleted: Int = 0, minuteDeleted: Int = 0, hourDeleted: Int = 0, resourcesDeleted: Int = 0) {
        (self.rawToMinute, self.minuteToHour, self.rawDeleted, self.minuteDeleted, self.hourDeleted, self.resourcesDeleted) =
            (rawToMinute, minuteToHour, rawDeleted, minuteDeleted, hourDeleted, resourcesDeleted)
    }
}

public extension HistoryWindow {
    var resolution: Resolution { self == .day ? .minute : (self == .week ? .hour : .raw) }
    func isAvailable(_ policy: RetentionPolicy) -> Bool { seconds <= policy.window(for: resolution) }
}

struct CachedSource: Equatable { let kind: String, displayName: String? }
struct StoreResourceKey: Hashable { let source: SourceID, resource: ResourceID }
struct CachedMetric {
    let id: Int64
    var descriptor: MetricDescriptor?
}

struct CachedSeries {
    struct State: Equatable { var firstSeen: TimeInterval, lastSeen: TimeInterval, expectedInterval: TimeInterval? }
    let id: Int64
    var current: State, flushed: State
    var isDirty: Bool { current != flushed }
    mutating func markFlushed() { flushed = current }

    mutating func record(timestamp ts: TimeInterval, expectedInterval: TimeInterval?, flushInterval: TimeInterval) -> Bool {
        current.firstSeen = min(current.firstSeen, ts)
        current.lastSeen = max(current.lastSeen, ts)
        current.expectedInterval = expectedInterval ?? current.expectedInterval
        return current.firstSeen < flushed.firstSeen
            || current.expectedInterval != flushed.expectedInterval
            || (current.lastSeen - flushed.lastSeen) >= flushInterval
    }
}

enum CompactionTier: CaseIterable {
    case rawToMinute, minuteToHour

    var spec: (source: Resolution, target: Resolution, bucket: Int, metaKey: String, pruneKey: String) {
        self == .rawToMinute
            ? (.raw, .minute, 60, "compaction_raw_watermark", "raw_pruned_before")
            : (.minute, .hour, 3_600, "compaction_minute_watermark", "minute_pruned_before")
    }
    var step: TimeInterval { Double(spec.bucket) }
    func alignedFloor(_ ts: TimeInterval) -> TimeInterval { floor(ts / step) * step }
    func delay(in policy: RetentionPolicy) -> TimeInterval { self == .rawToMinute ? policy.rawToMinuteDelay : policy.minuteToHourDelay }
    func window(in policy: RetentionPolicy) -> TimeInterval { self == .rawToMinute ? policy.rawWindow : policy.minuteWindow }
    func unprunedStart(prunedBefore: TimeInterval?) -> TimeInterval {
        guard let prunedBefore else { return -Double.greatestFiniteMagnitude }
        let aligned = ceil(prunedBefore / step) * step
        return aligned == 0 ? 0 : aligned
    }
}

extension MetricStore {
    struct DebugStats: Sendable {
        struct TierTimestamps: Equatable, Sendable { let raw: TimeInterval?, minute: TimeInterval? }
        let sourceWriteCount, resourceWriteCount, seriesMetadataWriteCount: Int
        let preparedStatementCount, optimizeCount: Int
        let autoVacuumMode, pageCount, freelistCount: Int64
        let cachedSeriesCount, cachedMetricCount, metricRowCount, resourceRowCount: Int
        let hasPendingWALTruncate, hasPendingAutoVacuumUpgrade: Bool
        let compactionWatermarks, pruneCutoffs: TierTimestamps
    }

    static let seriesIDByKeySQL = "SELECT s.id FROM series s JOIN metric m ON m.id = s.metric_id WHERE m.source_id = ? AND m.resource_id = ? AND m.name = ? AND s.attributes_json = ?"
    static let seriesMetadataSelectSQL = "SELECT m.source_id, m.resource_id, m.name, m.instrument, m.temporality, m.is_monotonic, m.unit, m.shape, m.semantics, s.attributes_json, s.first_seen, s.last_seen, s.expected_interval FROM series s JOIN metric m ON m.id = s.metric_id"
    static let seriesMetadataWithIDSelectSQL = "SELECT s.id, m.source_id, m.resource_id, m.name, m.instrument, m.temporality, m.is_monotonic, m.unit, m.shape, m.semantics, s.attributes_json, s.first_seen, s.last_seen, s.expected_interval FROM series s JOIN metric m ON m.id = s.metric_id"
    static let recentSeriesSQL = "\(seriesMetadataWithIDSelectSQL) WHERE s.last_seen >= ?"
    static let activeSeriesSQL = "\(seriesMetadataSelectSQL) WHERE s.last_seen >= ?"
    static let expiredSeriesDeleteSQL = "DELETE FROM series WHERE last_seen < ? "
        + Resolution.allCases.map { "AND NOT EXISTS (SELECT 1 FROM \($0.tableName) WHERE series_id = series.id)" }.joined(separator: " ")
        + " RETURNING id"
    static let orphanMetricDeleteSQL = "DELETE FROM metric WHERE NOT EXISTS (SELECT 1 FROM series WHERE metric_id = metric.id) RETURNING source_id, resource_id, name"
    static let orphanResourceDeleteSQL = "DELETE FROM resource WHERE source_id = ? AND id = ? AND NOT EXISTS (SELECT 1 FROM metric WHERE source_id = resource.source_id AND resource_id = resource.id)"

    static func rollupSQL(from source: Resolution, to target: Resolution, bucket: Int) -> String {
        let floorBucket = "(CAST(ts / \(bucket).0 AS INTEGER) - (ts < CAST(ts / \(bucket).0 AS INTEGER) * \(bucket))) * \(bucket)"
        return """
            INSERT OR REPLACE INTO \(target.tableName)(series_id, ts, value)
            SELECT series_id, \(floorBucket) AS bucket_ts, AVG(value)
            FROM \(source.tableName) WHERE ts >= ? AND ts < ?
            GROUP BY series_id, bucket_ts
            """
    }

    static func openAndInitialize(at path: String) throws -> (
        SQLiteDatabase, [CompactionTier: TimeInterval], [CompactionTier: TimeInterval], Bool, Bool, TimeInterval?
    ) {
        let database = try SQLiteDatabase(path: path)
        do {
            try database.execute("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
            let version = try database.withStatement("SELECT value FROM meta WHERE key = 'schema_version'") {
                try $0.step() ? (Int($0.text(at: 0) ?? "") ?? 0) : 0
            }
            guard version <= 1 else { throw StoreError.unsupportedSchema(version) }
            try database.execute(schemaDDL)
            if version != 1 { try database.execute("INSERT OR REPLACE INTO meta(key, value) VALUES('schema_version', '1')") }

            let wasLegacyAutoVacuum = database.autoVacuumMode != SQLiteDatabase.incrementalAutoVacuumMode
            let autoVacuumReady = try database.ensureIncrementalAutoVacuum()
            var needsWALTruncate = false
            if wasLegacyAutoVacuum && autoVacuumReady && path != ":memory:" {
                let checkpoint = database.withBoundedBusyTimeout { database.checkpointTruncate() }
                needsWALTruncate = checkpoint.busy || !checkpoint.isTruncated
            }
            let optimizedOnOpen = try database.withBoundedBusyTimeout { try database.optimize(mask: SQLiteDatabase.openOptimizeMask) }
            let meta = Dictionary(
                try database.withStatement("SELECT key, value FROM meta") { try $0.readAll { ($0.string(at: 0), $0.string(at: 1)) } },
                uniquingKeysWith: { _, latest in latest }
            )
            func finiteMeta(_ key: String) -> TimeInterval? { meta[key].flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil } }
            let watermarks = Dictionary(uniqueKeysWithValues: CompactionTier.allCases.compactMap { tier in finiteMeta(tier.spec.metaKey).map { (tier, $0) } })
            let pruned = Dictionary(uniqueKeysWithValues: CompactionTier.allCases.compactMap { tier in finiteMeta(tier.spec.pruneKey).map { (tier, $0) } })
            return (database, watermarks, pruned, needsWALTruncate, !autoVacuumReady, optimizedOnOpen ? Date().timeIntervalSince1970 : nil)
        } catch {
            database.close()
            throw error
        }
    }

    private static var schemaDDL: String {
        let pointTables = Resolution.allCases.map {
            "CREATE TABLE IF NOT EXISTS \($0.tableName) (series_id INTEGER NOT NULL, ts REAL NOT NULL, value REAL NOT NULL, PRIMARY KEY (series_id, ts), FOREIGN KEY (series_id) REFERENCES series(id) ON DELETE CASCADE) WITHOUT ROWID; CREATE INDEX IF NOT EXISTS idx_\($0.tableName)_ts ON \($0.tableName)(ts);"
        }.joined(separator: "\n")
        return """
            CREATE TABLE IF NOT EXISTS source (id TEXT PRIMARY KEY, kind TEXT NOT NULL, display_name TEXT, created_at REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS resource (source_id TEXT NOT NULL, id TEXT NOT NULL, attributes_json TEXT NOT NULL, first_seen REAL NOT NULL, last_seen REAL NOT NULL, PRIMARY KEY (source_id, id), FOREIGN KEY (source_id) REFERENCES source(id) ON DELETE CASCADE);
            CREATE TABLE IF NOT EXISTS metric (id INTEGER PRIMARY KEY AUTOINCREMENT, source_id TEXT NOT NULL, resource_id TEXT NOT NULL, name TEXT NOT NULL, instrument TEXT NOT NULL, temporality TEXT NOT NULL, is_monotonic INTEGER NOT NULL, unit TEXT NOT NULL, shape TEXT NOT NULL, semantics TEXT NOT NULL, UNIQUE (source_id, resource_id, name), FOREIGN KEY (source_id, resource_id) REFERENCES resource(source_id, id) ON DELETE CASCADE);
            CREATE TABLE IF NOT EXISTS series (id INTEGER PRIMARY KEY AUTOINCREMENT, metric_id INTEGER NOT NULL, attributes_json TEXT NOT NULL, first_seen REAL NOT NULL, last_seen REAL NOT NULL, expected_interval REAL, UNIQUE (metric_id, attributes_json), FOREIGN KEY (metric_id) REFERENCES metric(id) ON DELETE CASCADE);
            CREATE INDEX IF NOT EXISTS idx_series_last_seen ON series(last_seen);
            CREATE INDEX IF NOT EXISTS idx_series_metric ON series(metric_id);
            CREATE INDEX IF NOT EXISTS idx_metric_source_resource ON metric(source_id, resource_id);
            \(pointTables)
            """
    }
}

/// Moves a corrupt file and sibling sidecars (`-wal`/`-shm`) to a timestamped `.corrupt-<epoch>` path,
/// pruning older backups so at most `maxRetainedBackups` remain on disk.
public enum FileQuarantine {
    public static let maxRetainedBackups = 2

    @discardableResult
    public static func quarantine(
        atPath path: String, sidecarSuffixes: [String] = [], now: Date = Date(), fileManager: FileManager = .default
    ) throws -> String {
        try SQLiteDatabase.rejectSymlinkPath(path, sidecarSuffixes: sidecarSuffixes)
        let epoch = now.timeIntervalSince1970
        let stamp = epoch.isNaN ? 0 : (epoch >= Double(Int.max) ? Int.max : (epoch <= Double(Int.min) ? Int.min : Int(epoch)))
        var base = "\(path).corrupt-\(stamp)"
        let suffixes = [""] + sidecarSuffixes
        if suffixes.contains(where: { fileManager.fileExists(atPath: base + $0) }) { base += "-\(UUID().uuidString.prefix(8))" }
        for suffix in suffixes where fileManager.fileExists(atPath: path + suffix) {
            try fileManager.moveItem(atPath: path + suffix, toPath: base + suffix)
        }
        pruneOlderBackups(forPath: path, keeping: base, sidecarSuffixes: sidecarSuffixes, fileManager: fileManager)
        return base
    }

    @discardableResult
    public static func quarantine(
        at url: URL, sidecarSuffixes: [String] = [], now: Date = Date(), fileManager: FileManager = .default
    ) throws -> URL {
        URL(fileURLWithPath: try quarantine(atPath: url.path, sidecarSuffixes: sidecarSuffixes, now: now, fileManager: fileManager))
    }

    private static func pruneOlderBackups(
        forPath path: String, keeping currentBasePath: String, sidecarSuffixes: [String], fileManager: FileManager
    ) {
        let url = URL(fileURLWithPath: path)
        let parentDir = url.deletingLastPathComponent()
        let prefix = "\(url.lastPathComponent).corrupt-"
        let currentBaseName = URL(fileURLWithPath: currentBasePath).lastPathComponent
        guard let entries = try? fileManager.contentsOfDirectory(atPath: parentDir.path) else { return }

        let nonEmptySidecars = sidecarSuffixes.filter { !$0.isEmpty }
        var backupBases: Set<String> = []
        for entry in entries where entry.hasPrefix(prefix) {
            if let suffix = nonEmptySidecars.first(where: { entry.hasSuffix($0) }) {
                let stripped = String(entry.dropLast(suffix.count))
                backupBases.insert(stripped.hasPrefix(prefix) ? stripped : entry)
            } else {
                backupBases.insert(entry)
            }
        }
        guard backupBases.count > maxRetainedBackups else { return }

        let sorted = backupBases.sorted { lhs, rhs in
            if lhs == rhs { return false }
            if lhs == currentBaseName { return true }
            if rhs == currentBaseName { return false }
            let leftStamp = parsedEpoch(from: lhs, prefix: prefix), rightStamp = parsedEpoch(from: rhs, prefix: prefix)
            if leftStamp != rightStamp { return leftStamp > rightStamp }
            let leftMTime = modificationTime(of: parentDir.appendingPathComponent(lhs).path, fileManager: fileManager)
            let rightMTime = modificationTime(of: parentDir.appendingPathComponent(rhs).path, fileManager: fileManager)
            if leftMTime != rightMTime { return leftMTime > rightMTime }
            return lhs > rhs
        }

        let suffixes = [""] + nonEmptySidecars
        for victim in sorted.dropFirst(maxRetainedBackups) {
            for suffix in suffixes {
                let target = parentDir.appendingPathComponent(victim + suffix).path
                if fileManager.fileExists(atPath: target) { try? fileManager.removeItem(atPath: target) }
            }
        }
    }

    private static func parsedEpoch(from name: String, prefix: String) -> Int {
        let remainder = name.dropFirst(prefix.count)
        guard let first = remainder.first else { return .min }
        var index = first == "-" ? remainder.index(after: remainder.startIndex) : remainder.startIndex
        let digitsStart = index
        while index < remainder.endIndex, remainder[index].isASCII, remainder[index].isNumber {
            index = remainder.index(after: index)
        }
        guard index > digitsStart else { return .min }
        return Int(remainder[remainder.startIndex..<index]) ?? .min
    }

    private static func modificationTime(of path: String, fileManager: FileManager) -> TimeInterval {
        ((try? fileManager.attributesOfItem(atPath: path)[.modificationDate]) as? Date)?.timeIntervalSince1970 ?? -.infinity
    }
}
