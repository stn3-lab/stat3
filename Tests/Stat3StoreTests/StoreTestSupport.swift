import Foundation
import XCTest
import Stat3Model
@testable import Stat3Store

/// Shared temporary-database, WAL inspection, and fixture helpers for `Stat3StoreTests`.
enum StoreTestSupport {
    static let sqliteSidecars = ["", "-wal", "-shm"]
    static let source: SourceID = "local"
    static let resource: ResourceID = "host-1"

    static func date(_ ts: TimeInterval) -> Date { Date(timeIntervalSince1970: ts) }

    static func removeSQLiteFiles(atPath path: String) {
        for suffix in sqliteSidecars { try? FileManager.default.removeItem(atPath: path + suffix) }
    }

    static func tempStoreURL(_ prefix: String, in testCase: XCTestCase) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString).sqlite")
        testCase.addTeardownBlock { removeSQLiteFiles(atPath: url.path) }
        return url
    }

    static func fileBytes(_ path: String) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? NSNumber)?.int64Value ?? 0
    }
    static func walBytes(for url: URL) -> Int64 { fileBytes(url.path + "-wal") }

    static func openStore(path: String = ":memory:") throws -> MetricStore {
        let store = try MetricStore(path: path)
        try store.register(source: source, kind: "local")
        try store.register(resource: resource, source: source)
        return store
    }
    static func openStore(at url: URL) throws -> MetricStore { try openStore(path: url.path) }

    static func openCPUFixture(path: String = ":memory:") throws -> (store: MetricStore, descriptor: MetricDescriptor, key: SeriesKey) {
        let store = try openStore(path: path), descriptor = try cpuDescriptor()
        return (store, descriptor, SeriesKey(metric: descriptor.identity))
    }

    static func persistedCPUFixture(_ prefix: String, in testCase: XCTestCase) throws -> (url: URL, descriptor: MetricDescriptor, key: SeriesKey) {
        let descriptor = try cpuDescriptor()
        return (tempStoreURL(prefix, in: testCase), descriptor, SeriesKey(metric: descriptor.identity))
    }

    @discardableResult
    private static func withStore<T>(_ store: MetricStore, _ body: (MetricStore) throws -> T) throws -> T {
        defer { store.close() }
        return try body(store)
    }
    @discardableResult
    static func withPersistedStore<T>(at url: URL, _ body: (MetricStore) throws -> T) throws -> T {
        try withStore(try openStore(at: url), body)
    }
    @discardableResult
    static func withReopenedStore<T>(at url: URL, _ body: (MetricStore) throws -> T) throws -> T {
        try withStore(try MetricStore(url: url), body)
    }

    static func closeReader(_ reader: SQLiteDatabase) throws {
        try reader.execute("COMMIT;")
        reader.close()
    }

    static func tempDirectory(_ prefix: String, in testCase: XCTestCase) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        testCase.addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    static func cpuDescriptor() throws -> MetricDescriptor {
        try BuiltinMetrics.cpuUtilization.descriptor(source: source, resource: resource)
    }

    static func descriptor(
        source: SourceID = source, resource: ResourceID = resource, name: MetricName, instrument: Instrument = .gauge,
        temporality: Temporality = .unspecified, monotonic: Bool = false, unit: MetricUnit = .bytes,
        shape: MetricShape = .scalar, semantics: MetricSemantics = .memory
    ) throws -> MetricDescriptor {
        try MetricDescriptor(
            identity: MetricIdentity(source: source, resource: resource, name: name),
            instrument: instrument, temporality: temporality, isMonotonic: monotonic,
            unit: unit, shape: shape, semantics: semantics
        )
    }

    static func countDescriptor(source: SourceID = source, resource: ResourceID = resource, name: MetricName) throws -> MetricDescriptor {
        try descriptor(source: source, resource: resource, name: name, unit: .count, semantics: .count)
    }

    static func withTempCPUStore(
        _ prefix: String, in testCase: XCTestCase,
        _ body: (MetricStore, URL, MetricDescriptor, SeriesKey) throws -> Void
    ) throws {
        let (url, descriptor, key) = try persistedCPUFixture(prefix, in: testCase)
        try withPersistedStore(at: url) { try body($0, url, descriptor, key) }
    }

    static func writeSeries(
        _ store: MetricStore, _ descriptor: MetricDescriptor, count: Int, start: TimeInterval,
        value: (Int) -> Double = { Double($0) }
    ) throws {
        try writePoints(store, descriptor, (0..<count).map { (start + Double($0), value($0)) })
    }

    static func sample(_ descriptor: MetricDescriptor, _ value: Double, at timestamp: TimeInterval, attributes: MetricAttributes = [:]) throws -> Sample {
        try Sample(series: SeriesKey(metric: descriptor.identity, attributes: attributes), timestamp: date(timestamp), value: .scalar(value))
    }

    static func write(_ store: MetricStore, descriptor: MetricDescriptor, samples: [Sample], interval: TimeInterval? = 1) throws {
        var intervals: [SeriesKey: TimeInterval] = [:]
        if let interval { for sample in samples { intervals[sample.series] = interval } }
        try store.write(SampleBatch(descriptors: [descriptor], samples: samples, expectedIntervals: intervals))
    }

    static func writeOne(
        _ store: MetricStore, _ descriptor: MetricDescriptor, _ value: Double, at ts: TimeInterval,
        attributes: MetricAttributes = [:], interval: TimeInterval? = 1
    ) throws {
        try writePoints(store, descriptor, [(ts, value)], attributes: attributes, interval: interval)
    }

    static func writePoints(
        _ store: MetricStore, _ descriptor: MetricDescriptor, _ points: [(TimeInterval, Double)],
        attributes: MetricAttributes = [:], interval: TimeInterval? = 1
    ) throws {
        try write(store, descriptor: descriptor, samples: try points.map { try sample(descriptor, $0.1, at: $0.0, attributes: attributes) }, interval: interval)
    }

    static func storedPoints(_ points: [(TimeInterval, Double)]) -> [StoredPoint] {
        points.map { StoredPoint(timestamp: date($0.0), value: $0.1) }
    }

    /// Opens a separate connection holding an active WAL read snapshot on `url`.
    static func openReaderSnapshot(
        at url: URL,
        query: String = "SELECT COUNT(*) FROM point_raw"
    ) throws -> (reader: SQLiteDatabase, count: Int64?) {
        let reader = try SQLiteDatabase(path: url.path)
        do {
            try reader.execute("BEGIN DEFERRED;")
            let count = try reader.queryOne(query) { $0.int64(at: 0) }
            return (reader, count)
        } catch {
            reader.close()
            throw error
        }
    }
}
