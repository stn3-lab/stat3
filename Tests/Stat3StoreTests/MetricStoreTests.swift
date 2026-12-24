import os
import XCTest
import Stat3Model
@testable import Stat3Store

final class MetricStoreTests: XCTestCase {
    private typealias S = StoreTestSupport
    private static let nonFiniteDates = [TimeInterval.nan, .infinity, -.infinity].map(Date.init(timeIntervalSinceReferenceDate:))
    private static func rampValue(_ index: Int) -> Double { Double(index % 100) / 100.0 }

    private func assertSeries(_ store: MetricStore, _ key: SeriesKey, from: TimeInterval, to: TimeInterval, resolution: Resolution = .raw, equals expected: [(TimeInterval, Double)], file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try store.series(for: key, from: S.date(from), to: S.date(to), resolution: resolution), S.storedPoints(expected), file: file, line: line)
    }
    private func assertSeriesValues(_ store: MetricStore, _ key: SeriesKey, from: TimeInterval, to: TimeInterval, resolution: Resolution = .raw, equals expected: [Double], file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try store.series(for: key, from: S.date(from), to: S.date(to), resolution: resolution).map(\.value), expected, file: file, line: line)
    }
    private func assertLatestValue(_ store: MetricStore, _ key: SeriesKey, equals expected: Double?, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) throws { XCTAssertEqual(try store.latest(for: key)?.point.value, expected, message, file: file, line: line) }
    private func assertTiers(_ tiers: MetricStore.DebugStats.TierTimestamps, raw: TimeInterval?, minute: TimeInterval?, file: StaticString = #filePath, line: UInt = #line) { XCTAssertEqual([tiers.raw, tiers.minute], [raw, minute], file: file, line: line) }
    private func assertMetadata(_ store: MetricStore, _ key: SeriesKey, firstSeen: TimeInterval? = nil, lastSeen: TimeInterval? = nil, expectedInterval: TimeInterval? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        let meta = try XCTUnwrap(store.metadata(for: key), file: file, line: line)
        if let firstSeen { XCTAssertEqual(meta.firstSeen, S.date(firstSeen), file: file, line: line) }
        if let lastSeen { XCTAssertEqual(meta.lastSeen, S.date(lastSeen), file: file, line: line) }
        if let expectedInterval { XCTAssertEqual(meta.expectedInterval, expectedInterval, file: file, line: line) }
    }
    private func assertNoCompaction(_ result: MaintenanceResult, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) { XCTAssertEqual([result.rawToMinute, result.minuteToHour], [0, 0], message, file: file, line: line) }
    private func assertInvalidData<T>(_ label: String, file: StaticString = #filePath, line: UInt = #line, _ operation: () throws -> T) {
        XCTAssertThrowsError(try operation(), file: file, line: line) {
            guard case StoreError.invalidData = $0 else { return XCTFail("expected invalidData for \(label), got \($0)", file: file, line: line) }
        }
    }
    private func assertRowCounts(_ store: MetricStore, metrics: Int, resources: Int, file: StaticString = #filePath, line: UInt = #line) { XCTAssertEqual([store.debugStats.metricRowCount, store.debugStats.resourceRowCount], [metrics, resources], file: file, line: line) }
    private func assertFast(_ message: String, file: StaticString = #filePath, line: UInt = #line, _ operation: () throws -> Void) rethrows {
        let start = Date()
        try operation()
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0, message, file: file, line: line)
    }
    private func withPersistedFixture<T>(_ prefix: String, write: (MetricStore, URL, MetricDescriptor, SeriesKey) throws -> T, reopen: (MetricStore, URL, MetricDescriptor, SeriesKey, T) throws -> Void = { _, _, _, _, _ in }) throws {
        let (url, descriptor, key) = try S.persistedCPUFixture(prefix, in: self)
        let state = try S.withPersistedStore(at: url) { try write($0, url, descriptor, key) }
        try S.withReopenedStore(at: url) { try reopen($0, url, descriptor, key, state) }
    }
    @discardableResult
    private func releaseAndDrainWAL(_ reader: SQLiteDatabase, on store: MetricStore, url: URL, now: Date, file: StaticString = #filePath, line: UInt = #line) throws -> MaintenanceResult {
        try S.closeReader(reader)
        let result = try store.maintain(now: now)
        XCTAssertTrue(!store.debugStats.hasPendingWALTruncate && S.walBytes(for: url) == 0, file: file, line: line)
        return result
    }

    func testWriteLatestDuplicateReplacementBatchAndRegistration() throws {
        let (store, descriptor, key) = try S.openCPUFixture()
        XCTAssertTrue(try store.latest(for: key) == nil && store.metadata(for: key) == nil)
        let reading = try S.sample(descriptor, 0.42, at: 100)
        XCTAssertEqual(try store.write(SampleBatch(descriptors: [descriptor], samples: [reading])), 1)
        let latest = try XCTUnwrap(store.latest(for: reading.series))
        XCTAssertTrue(latest.point.timestamp == S.date(100) && latest.metadata.key == reading.series && abs(latest.point.value - 0.42) < 0.0001)
        XCTAssertEqual([latest.metadata.descriptor, try store.descriptor(for: descriptor.identity)], [descriptor, descriptor])
        try assertSeries(store, reading.series, from: 0, to: 200, equals: [(100, 0.42)])
        try S.writeOne(store, descriptor, 2, at: 100)
        try assertSeriesValues(store, key, from: 0, to: 200, equals: [2])

        let bare = try MetricStore(path: ":memory:")
        XCTAssertThrowsError(try bare.write(SampleBatch(descriptors: [descriptor], samples: [try S.sample(descriptor, 1, at: 100)]))) { error in
            guard case StoreError.unknownResource = error else { return XCTFail("expected unknownResource, got \(error)") }
        }

        let readKey = SeriesKey(metric: descriptor.identity, attributes: ["direction": "read"]), writeKey = SeriesKey(metric: descriptor.identity, attributes: ["direction": "write"])
        try S.write(store, descriptor: descriptor, samples: [
            try S.sample(descriptor, 1, at: 100, attributes: readKey.attributes), try S.sample(descriptor, 2, at: 100, attributes: writeKey.attributes),
            try S.sample(descriptor, 3, at: 101, attributes: readKey.attributes), try S.sample(descriptor, 4, at: 101, attributes: writeKey.attributes),
        ], interval: 2)
        for (k, latest) in [(readKey, 3.0), (writeKey, 4.0)] { try assertLatestValue(store, k, equals: latest) }
        try assertSeriesValues(store, readKey, from: 0, to: 200, equals: [1, 3])
        try assertMetadata(store, readKey, lastSeen: 101)
        try assertMetadata(store, writeKey, expectedInterval: 2)
        try store.write(SampleBatch(descriptors: [descriptor], samples: [
            try S.sample(descriptor, 5, at: 99, attributes: readKey.attributes), try S.sample(descriptor, 6, at: 102, attributes: writeKey.attributes),
        ]))
        try assertMetadata(store, readKey, firstSeen: 99, lastSeen: 101, expectedInterval: 2)
        try assertLatestValue(store, writeKey, equals: 6)
    }

    func testWriteAcceptsASumAndRejectsAHistogram() throws {
        let store = try S.openStore()
        let sum = try S.descriptor(name: "system.cpu.seconds.rate", instrument: .sum, temporality: .cumulative, monotonic: true, unit: .bytesPerSecond, semantics: .rate)
        XCTAssertNoThrow(try store.write(SampleBatch(descriptors: [sum], samples: [])))
        let histogram = try S.descriptor(name: "system.latency", instrument: .histogram, temporality: .delta, unit: .second, shape: .distribution, semantics: .duration)
        XCTAssertThrowsError(try store.write(SampleBatch(descriptors: [histogram], samples: []))) { XCTAssertEqual($0 as? StoreError, .unsupportedInstrument(.histogram)) }
    }

    func testMaintenanceAggregatesRetainsIsIdempotentAndAlignsFloorBuckets() throws {
        let (store, descriptor, _) = try S.openCPUFixture(), now = S.date(10_000_000), nowTS = now.timeIntervalSince1970
        let recent: MetricAttributes = ["case": "recent"], halfDay: MetricAttributes = ["case": "half-day"], eightDays: MetricAttributes = ["case": "eight-days"]
        try S.write(store, descriptor: descriptor, samples: [
            try S.sample(descriptor, 4, at: nowTS - 600, attributes: recent),
            try S.sample(descriptor, 2, at: nowTS - 30 * 3_600, attributes: halfDay),
            try S.sample(descriptor, 5, at: nowTS - 8 * 86_400, attributes: eightDays),
        ])
        XCTAssertGreaterThan(try store.maintain(now: now).rawToMinute, 0)
        let recentKey = SeriesKey(metric: descriptor.identity, attributes: recent), halfDayKey = SeriesKey(metric: descriptor.identity, attributes: halfDay), eightDayKey = SeriesKey(metric: descriptor.identity, attributes: eightDays)
        let checks: [(SeriesKey, TimeInterval, Resolution, [Double])] = [
            (recentKey, nowTS - 3_600, .raw, [4.0]), (recentKey, nowTS - 3_600, .minute, [4.0]),
            (halfDayKey, nowTS - 2 * 86_400, .raw, []), (halfDayKey, nowTS - 2 * 86_400, .minute, []), (halfDayKey, nowTS - 2 * 86_400, .hour, [2.0]),
        ]
        for (key, fromTS, resolution, expected) in checks { try assertSeriesValues(store, key, from: fromTS, to: nowTS, resolution: resolution, equals: expected) }
        for resolution in Resolution.allCases { XCTAssertTrue(try store.series(for: eightDayKey, from: .distantPast, to: now, resolution: resolution).isEmpty, resolution.rawValue) }
        let (idemStore, idemDesc, _) = try S.openCPUFixture(), idemKey = SeriesKey(metric: idemDesc.identity, attributes: recent)
        try S.writePoints(idemStore, idemDesc, [(nowTS - 300, 1), (nowTS - 290, 3)], attributes: recent)
        try idemStore.maintain(now: now)
        let first = try idemStore.series(for: idemKey, from: now.addingTimeInterval(-3_600), to: now, resolution: .minute)
        try idemStore.maintain(now: now)
        XCTAssertTrue(first == (try idemStore.series(for: idemKey, from: now.addingTimeInterval(-3_600), to: now, resolution: .minute)) && first.first?.value == 2)
        let (epochStore, epochDesc, epochKey) = try S.openCPUFixture()
        try S.writePoints(epochStore, epochDesc, [(-120, 10), (0, 20)])
        XCTAssertEqual(try epochStore.maintain(now: S.date(3_600)).rawToMinute, 2)
        try assertSeriesValues(epochStore, epochKey, from: -300, to: 300, resolution: .minute, equals: [10, 20])
        let (floorStore, floorDesc, floorKey) = try S.openCPUFixture()
        try S.writePoints(floorStore, floorDesc, [(-119.5, 10), (-60.5, 30), (-59.5, 40), (-0.5, 60), (0.0, 100), (59.5, 200), (60.0, 300)])
        try floorStore.maintain(now: S.date(10_800))
        try assertSeries(floorStore, floorKey, from: -3_600, to: 3_600, resolution: .minute, equals: [(-120, 20), (-60, 50), (0, 150), (60, 300)])
        try assertSeries(floorStore, floorKey, from: -7_200, to: 10_800, resolution: .hour, equals: [(-3_600, 35), (0, 225)])
    }

    func testStorePersistsUpsertsAndUpdatesDescriptorsAcrossReopen() throws {
        try withPersistedFixture("stat3", write: { store, _, descriptor, _ in
            try S.writeOne(store, descriptor, 7, at: 500, interval: nil)
        }, reopen: { reopened, _, descriptor, key, _ in
            let latest = try XCTUnwrap(reopened.latest(for: key))
            XCTAssertTrue(latest.point.value == 7 && latest.metadata.descriptor == descriptor)
        })
        let coreAttrs: MetricAttributes = ["core": "0"]
        try withPersistedFixture("stat3-returning", write: { store, _, descriptor, _ in
            try S.writeOne(store, descriptor, 0.25, at: 500, attributes: coreAttrs, interval: 5)
        }, reopen: { reopened, _, descriptor, _, _ in
            let key = SeriesKey(metric: descriptor.identity, attributes: coreAttrs)
            try S.writeOne(reopened, descriptor, 0.75, at: 600, attributes: coreAttrs, interval: nil)
            try assertMetadata(reopened, key, firstSeen: 500, lastSeen: 600, expectedInterval: 5)
            try assertSeriesValues(reopened, key, from: 0, to: 1_000, equals: [0.25, 0.75])
        })
        let initial = try S.descriptor(name: "custom.throughput"), identity = initial.identity, throughputKey = SeriesKey(metric: identity)
        let updated = try S.descriptor(name: "custom.throughput", instrument: .sum, temporality: .cumulative, monotonic: true, unit: .bytesPerSecond, semantics: .rate)
        func assertDesc(_ store: MetricStore, _ expected: MetricDescriptor) throws { XCTAssertEqual([try store.descriptor(for: identity), try store.latest(for: throughputKey)?.metadata.descriptor], [expected, expected]) }
        try withPersistedFixture("stat3-descriptor-update", write: { store, _, _, _ in
            for (desc, val, ts) in [(initial, 100.0, 1_000.0), (updated, 250.0, 1_005.0)] {
                try S.writeOne(store, desc, val, at: ts)
                try assertDesc(store, desc)
            }
        }, reopen: { reopened, _, _, _, _ in try assertDesc(reopened, updated) })
    }

    func testClearHistoryRecentSeriesFileSizeAndVacuumFailure() throws {
        let (store, descriptor, key) = try S.openCPUFixture()
        XCTAssertNil(store.fileSize)
        try S.writeOne(store, descriptor, 0.42, at: 100)
        XCTAssertTrue(try store.latest(for: key) != nil && store.clearHistory() > 0 && store.latest(for: key) == nil)
        try S.writeOne(store, descriptor, 0.55, at: 101)
        try assertLatestValue(store, key, equals: 0.55)
        let (recentStore, recentDesc, _) = try S.openCPUFixture(), now = Date().timeIntervalSince1970
        try S.writePoints(recentStore, recentDesc, [(now - 180, 0.2), (now - 120, 0.4), (now - 60, 0.6)])
        let recent = try recentStore.recentSeries(since: S.date(now - 3_600), maximumPointsPerSeries: 1_800)
        XCTAssertTrue(recent.count == 1 && recent.first?.key.metric == recentDesc.identity && recent.first?.points.map(\.value) == [0.2, 0.4, 0.6])
        XCTAssertEqual(try recentStore.recentSeries(since: S.date(now - 3_600), maximumPointsPerSeries: 2).first?.points.map(\.value), [0.4, 0.6])
        XCTAssertTrue(try recentStore.recentSeries(since: S.date(now - 30)).isEmpty)
        try S.withTempCPUStore("stat3-filesize", in: self) { diskStore, url, fileDesc, _ in
            try S.writeSeries(diskStore, fileDesc, count: 100, start: 1_000)
            let mainSize = S.fileBytes(url.path), walSize = S.walBytes(for: url), shmSize = S.fileBytes(url.path + "-shm"), reportedSize = try XCTUnwrap(diskStore.fileSize)
            XCTAssertTrue(walSize > 0 && reportedSize == mainSize + walSize + shmSize && reportedSize > mainSize)
        }
        try S.withTempCPUStore("stat3-clear-vacuum-full", in: self) { vacStore, _, vacDesc, vacKey in
            try S.writePoints(vacStore, vacDesc, [(1_000, 0.25), (1_010, 0.75)])
            vacStore.setVacuumOverride { throw StoreError.sqlite("database or disk is full") }
            defer { vacStore.setVacuumOverride(nil) }
            XCTAssertEqual(try vacStore.clearHistory(), 2)
            XCTAssertTrue(try vacStore.latest(for: vacKey) == nil && vacStore.recentSeries(since: S.date(0)).isEmpty && vacStore.debugStats.hasPendingWALTruncate)
            try S.writeOne(vacStore, vacDesc, 0.6, at: 1_020)
            try assertLatestValue(vacStore, vacKey, equals: 0.6)
        }
    }

    func testPreparedStatementsCachedRegistersMetadataFlushesAndCacheBounds() throws {
        let (store, descriptor, key) = try S.openCPUFixture()
        try S.writeOne(store, descriptor, 1, at: 1_000)
        _ = try (store.latest(for: key), store.series(for: key, from: S.date(900), to: S.date(2_000)))
        let preparesAfterWarmup = store.debugStats.preparedStatementCount
        for offset in 1...20 {
            try S.writeOne(store, descriptor, Double(offset), at: 1_000 + Double(offset))
            try assertLatestValue(store, key, equals: Double(offset))
            XCTAssertEqual(try store.series(for: key, from: S.date(900), to: S.date(2_000)).count, offset + 1)
        }
        XCTAssertEqual(store.debugStats.preparedStatementCount, preparesAfterWarmup)
        let regStore = try MetricStore(path: ":memory:")
        let repeated: [(String, MetricAttributes, Int)] = Array(repeating: ("Local", ["arch": "arm64"], 1), count: 6)
        for (display, attrs, expectedWrites) in repeated + [("Local Host", ["arch": "arm64", "os": "macOS"], 2)] {
            try regStore.register(source: S.source, kind: "local", displayName: display)
            try regStore.register(resource: S.resource, source: S.source, attributes: attrs)
            XCTAssertEqual([regStore.debugStats.sourceWriteCount, regStore.debugStats.resourceWriteCount], [expectedWrites, expectedWrites])
        }
        try withPersistedFixture("stat3-series-meta", write: { metaStore, _, metaDesc, metaKey in
            let flushStep = MetricStore.seriesMetadataFlushInterval
            XCTAssertEqual(flushStep, 300)
            try S.writeOne(metaStore, metaDesc, 1, at: 1_000, interval: 1)
            XCTAssertEqual(metaStore.debugStats.seriesMetadataWriteCount, 1)
            for offset in 1...10 { try S.writeOne(metaStore, metaDesc, Double(offset), at: 1_000 + Double(offset), interval: 1) }
            XCTAssertEqual(metaStore.debugStats.seriesMetadataWriteCount, 1)
            try assertMetadata(metaStore, metaKey, lastSeen: 1_010)
            let intervalChangeTS = 1_011.0
            let dueTS = intervalChangeTS + flushStep
            for (value, ts, expectedWrites) in [(11.0, intervalChangeTS, 2), (41.0, dueTS, 3), (45.0, dueTS + 4, 3)] {
                try S.writeOne(metaStore, metaDesc, value, at: ts, interval: 2)
                XCTAssertEqual(metaStore.debugStats.seriesMetadataWriteCount, expectedWrites)
            }
            // A multi-sample batch crossing seriesMetadataFlushInterval updates series metadata once with the final timestamp.
            let batchStart = dueTS + flushStep
            try S.writePoints(metaStore, metaDesc, [(batchStart, 50), (batchStart + 20, 51), (batchStart + 60, 52)], interval: 2)
            XCTAssertEqual(metaStore.debugStats.seriesMetadataWriteCount, 4)
            try assertMetadata(metaStore, metaKey, lastSeen: batchStart + 60, expectedInterval: 2)
        }, reopen: { reopened, _, _, metaKey, _ in
            try assertMetadata(reopened, metaKey, lastSeen: 1_011 + MetricStore.seriesMetadataFlushInterval * 2 + 60, expectedInterval: 2)
        })
        let cacheStore = try S.openStore(), nowTS: TimeInterval = 20_000_000
        cacheStore.setCacheLimits(series: 8, metrics: 4)
        for index in 0..<20 {
            let ts = index < 15 ? nowTS - 10 * 86_400 + Double(index) : nowTS - 60 + Double(index)
            try S.writeOne(cacheStore, descriptor, Double(index), at: ts, attributes: ["ephemeral": "\(index)"])
            XCTAssertLessThanOrEqual(cacheStore.debugStats.cachedSeriesCount, 8)
        }
        try cacheStore.maintain(now: S.date(nowTS))
        XCTAssertTrue(try cacheStore.debugStats.cachedSeriesCount <= 5
                      && cacheStore.latest(for: SeriesKey(metric: descriptor.identity, attributes: ["ephemeral": "0"])) == nil
                      && cacheStore.latest(for: SeriesKey(metric: descriptor.identity, attributes: ["ephemeral": "19"])) != nil)
        try cacheStore.maintain(now: S.date(nowTS + 30 * 86_400))
        XCTAssertEqual([cacheStore.debugStats.cachedSeriesCount, cacheStore.debugStats.cachedMetricCount], [0, 0])
    }

    func testCorruptDatabaseFileAndSidecarsAreQuarantinedAndRecoveredCleanly() throws {
        let url = S.tempStoreURL("stat3-corrupt", in: self), garbage = Data("not a valid sqlite database file at all".utf8)
        for (suffix, data) in [("", garbage), ("-wal", Data("corrupt-wal".utf8)), ("-shm", Data("corrupt-shm".utf8))] { try data.write(to: URL(fileURLWithPath: url.path + suffix)) }
        let store = try S.openStore(at: url), quarantined = try XCTUnwrap(store.quarantinedCorruptPath)
        addTeardownBlock { S.removeSQLiteFiles(atPath: quarantined) }
        XCTAssertTrue(try quarantined.hasPrefix(url.path + ".corrupt-") && Data(contentsOf: URL(fileURLWithPath: quarantined)) == garbage)
        for suffix in ["-wal", "-shm"] { XCTAssertTrue(FileManager.default.fileExists(atPath: quarantined + suffix)) }

        let descriptor = try S.cpuDescriptor(), key = SeriesKey(metric: descriptor.identity)
        try S.writeOne(store, descriptor, 0.88, at: 1_234)
        try assertLatestValue(store, key, equals: 0.88)
        store.close()
        try S.withReopenedStore(at: url) { reopened in
            XCTAssertNil(reopened.quarantinedCorruptPath)
            try assertLatestValue(reopened, key, equals: 0.88)
        }
    }

    func testRetentionRollupAndRecentSeriesQueriesUseIndexesInsteadOfFullScans() throws {
        let store = try S.openStore()
        let deleteChecks: [(String, String, [String], String)] = Resolution.allCases.map {
            ($0.deleteBeforeSQL, "idx_point_\($0.rawValue)_ts", ["point_\($0.rawValue)"], "deleteBeforeSQL \($0)")
        }
        let queryChecks: [(String, String, [String], String)] = deleteChecks + [
            (MetricStore.rollupSQL(from: .raw, to: .minute, bucket: 60), "idx_point_raw_ts", ["point_raw"], ""),
            (MetricStore.rollupSQL(from: .minute, to: .hour, bucket: 3_600), "idx_point_minute_ts", ["point_minute"], ""),
            (MetricStore.recentSeriesSQL, "idx_series_last_seen", ["point_raw", "series", "metric"], "recentSeriesSQL"),
            (MetricStore.activeSeriesSQL, "idx_series_last_seen", ["series", "metric"], "activeSeriesSQL"),
            (MetricStore.orphanMetricDeleteSQL, "idx_series_metric", ["series"], "orphanMetricDeleteSQL"),
            (MetricStore.orphanResourceDeleteSQL, "idx_metric_source_resource", ["metric"], "orphanResourceDeleteSQL"),
        ]
        for (sql, index, tables, label) in queryChecks {
            let plan = try store.queryPlan(for: sql).joined(separator: " | "), msg = label.isEmpty ? plan : "\(label): \(plan)"
            XCTAssertTrue(plan.contains(index), msg)
            for table in tables { XCTAssertFalse(plan.contains("SCAN \(table)"), msg) }
        }
        try S.writePoints(store, try S.cpuDescriptor(), [(1_000, 0.1), (1_010, 0.2)])
        let recent = try store.recentSeries(since: S.date(1_005))
        XCTAssertTrue(recent.count == 1 && recent.first?.points.map(\.value) == [0.2])
    }

    func testWALTruncatesOnCloseClearMaintainAndRetriesAfterContention() throws {
        try S.withTempCPUStore("stat3-clear-truncate", in: self) { store, clearURL, descriptor, _ in
            try S.writeSeries(store, descriptor, count: 10_000, start: 10_000, value: Self.rampValue)
            let totalBefore = try XCTUnwrap(store.fileSize)
            XCTAssertTrue(S.walBytes(for: clearURL) > 0 && totalBefore > 100_000)
            XCTAssertEqual(try store.clearHistory(), 10_000)
            XCTAssertTrue(try S.walBytes(for: clearURL) == 0 && XCTUnwrap(store.fileSize) < totalBefore / 2)
        }
        let (closeURL, descriptor, key) = try S.persistedCPUFixture("stat3-close-truncate", in: self)
        try S.withPersistedStore(at: closeURL) { store in
            try S.writeSeries(store, descriptor, count: 500, start: 20_000)
            XCTAssertGreaterThan(S.walBytes(for: closeURL), 0)
        }
        XCTAssertEqual(S.walBytes(for: closeURL), 0)
        let maintainTS: TimeInterval = 50_000_000, nowTS: TimeInterval = 60_000_000
        try S.withTempCPUStore("stat3-maintain-truncate", in: self) { store, maintainURL, _, _ in
            try S.writeSeries(store, descriptor, count: 600, start: maintainTS - 7_200, value: Self.rampValue)
            XCTAssertGreaterThan(S.walBytes(for: maintainURL), 0)
            let result = try store.maintain(now: S.date(maintainTS))
            XCTAssertTrue(result.rawDeleted == 600 && result.rawToMinute > 0 && S.walBytes(for: maintainURL) == 0)
            XCTAssertFalse(try store.series(for: key, from: S.date(maintainTS - 10_000), to: S.date(maintainTS), resolution: .minute).isEmpty)
        }
        try S.withTempCPUStore("stat3-wal-retry", in: self) { store, retryURL, _, _ in
            store.setBusyTimeout(milliseconds: 50)
            func holdReaderAndWrite(seed: (Double, TimeInterval), burstCount: Int, burstStart: TimeInterval, value: (Int) -> Double = MetricStoreTests.rampValue) throws -> SQLiteDatabase {
                try S.writeOne(store, descriptor, seed.0, at: seed.1)
                let (reader, _) = try S.openReaderSnapshot(at: retryURL)
                try S.writeSeries(store, descriptor, count: burstCount, start: burstStart, value: value)
                return reader
            }
            let maintainReader = try holdReaderAndWrite(seed: (0.5, nowTS - 8_000), burstCount: 300, burstStart: nowTS - 7_200)
            defer { maintainReader.close() }
            let pruned = try store.maintain(now: S.date(nowTS))
            XCTAssertTrue(pruned.rawDeleted == 301 && store.debugStats.hasPendingWALTruncate && S.walBytes(for: retryURL) > 0)
            XCTAssertEqual(try releaseAndDrainWAL(maintainReader, on: store, url: retryURL, now: S.date(nowTS)).rawDeleted, 0)

            let clearReader = try holdReaderAndWrite(seed: (0.25, nowTS), burstCount: 50, burstStart: nowTS + 1) { Double($0 + 1) }
            defer { clearReader.close() }
            XCTAssertEqual(try store.clearHistory(), 51 + pruned.rawToMinute)
            try assertLatestValue(store, key, equals: nil)
            XCTAssertTrue(store.debugStats.hasPendingWALTruncate)
            try releaseAndDrainWAL(clearReader, on: store, url: retryURL, now: S.date(nowTS + 60))

            try store.register(resource: S.resource, source: S.source)
            store.setBusyTimeout(milliseconds: SQLiteDatabase.defaultBusyTimeoutMs)
            let closeReader = try holdReaderAndWrite(seed: (0.75, nowTS + 70), burstCount: 20, burstStart: nowTS + 71) { Double($0 + 1) }
            defer { closeReader.close() }
            assertFast("close() must not stall for the 5s default busy_timeout") { store.close() }
        }
    }

    func testMaintainPrunesOrphanedMetricsAndResourcesWhilePreservingFreshResources() throws {
        XCTAssertEqual(MaintenanceResult().resourcesDeleted, 0)
        let store = try S.openStore(), nowTS: TimeInterval = 30_000_000
        let ephemeral: ResourceID = "ephemeral-pod-42", secondOrphan: ResourceID = "orphan-2", fresh: ResourceID = "fresh-pod"
        for (res, attrs) in [(ephemeral, ["pod": "42"]), (fresh, ["pod": "fresh"])] { try store.register(resource: res, source: S.source, attributes: MetricAttributes(attrs)) }
        let activeMetric = try S.cpuDescriptor(), expiredMetric = try S.countDescriptor(name: "custom.old_metric"), podMetric = try S.countDescriptor(resource: ephemeral, name: "pod.requests")
        for (metric, val, ts) in [(activeMetric, 0.5, nowTS - 60), (expiredMetric, 1.0, nowTS - 10 * 86_400), (podMetric, 9.0, nowTS - 10 * 86_400)] { try S.writeOne(store, metric, val, at: ts) }
        assertRowCounts(store, metrics: 3, resources: 3)
        XCTAssertEqual(try store.maintain(now: S.date(nowTS)).resourcesDeleted, 1)
        assertRowCounts(store, metrics: 1, resources: 2)
        XCTAssertNotNil(try store.descriptor(for: activeMetric.identity))
        for gone in [expiredMetric, podMetric] { XCTAssertNil(try store.descriptor(for: gone.identity)) }

        let freshMetric = try S.countDescriptor(resource: fresh, name: "pod.requests"), secondMetric = try S.countDescriptor(resource: secondOrphan, name: "worker.jobs")
        try S.writeOne(store, freshMetric, 42, at: nowTS)
        try assertLatestValue(store, SeriesKey(metric: freshMetric.identity), equals: 42)
        try store.register(resource: ephemeral, source: S.source, attributes: ["pod": "42"])
        try store.register(resource: secondOrphan, source: S.source)
        for (metric, val) in [(podMetric, 12.0), (secondMetric, 2.0)] { try S.writeOne(store, metric, val, at: nowTS) }
        assertRowCounts(store, metrics: 4, resources: 4)
        try assertLatestValue(store, SeriesKey(metric: podMetric.identity), equals: 12)
        XCTAssertEqual(try store.maintain(now: S.date(nowTS)).resourcesDeleted, 0)

        let laterTS = nowTS + 10 * 86_400
        for (metric, val) in [(activeMetric, 0.6), (freshMetric, 43.0)] { try S.writeOne(store, metric, val, at: laterTS - 30) }
        XCTAssertEqual(try store.maintain(now: S.date(laterTS)).resourcesDeleted, 2)
        XCTAssertTrue(try store.debugStats.resourceRowCount == 2 && store.maintain(now: S.date(laterTS)).resourcesDeleted == 0)
    }

    func testMaintainSweepsOrphanedMetricsAndResourcesAfterClearHistory() throws {
        let store = try S.openStore(), nowTS: TimeInterval = 35_000_000
        let otlp: SourceID = "otlp", ephemeral: ResourceID = "otlp-ephemeral", fresh: ResourceID = "otlp-fresh"
        let ephemeralAttrs: MetricAttributes = ["service.name": "ephemeral"]
        try store.register(source: otlp, kind: "otlp")
        for (res, attrs) in [(ephemeral, ephemeralAttrs), (fresh, MetricAttributes(["service.name": "fresh"]))] { try store.register(resource: res, source: otlp, attributes: attrs) }

        let cpu = try S.cpuDescriptor(), podMetric = try S.countDescriptor(source: otlp, resource: ephemeral, name: "pod.requests"), podKey = SeriesKey(metric: podMetric.identity)
        for (metric, val) in [(cpu, 0.4), (podMetric, 9.0)] { try S.writeOne(store, metric, val, at: nowTS - 60) }
        assertRowCounts(store, metrics: 2, resources: 3)

        // clearHistory() drops series while preserving registries until maintain() sweeps silent ones.
        XCTAssertEqual(try store.clearHistory(), 2)
        assertRowCounts(store, metrics: 2, resources: 3)
        try S.writeOne(store, cpu, 0.5, at: nowTS - 10)
        XCTAssertEqual(try store.maintain(now: S.date(nowTS)).resourcesDeleted, 1)
        assertRowCounts(store, metrics: 1, resources: 2)
        XCTAssertTrue(try store.descriptor(for: cpu.identity) != nil && store.descriptor(for: podMetric.identity) == nil)

        // Re-registering with identical attributes must re-insert into SQLite (cache was pruned).
        try store.register(resource: ephemeral, source: otlp, attributes: ephemeralAttrs)
        try S.writeOne(store, podMetric, 15.0, at: nowTS + 5)
        try assertLatestValue(store, podKey, equals: 15.0)
        assertRowCounts(store, metrics: 2, resources: 3)

        // Immediate maintain() after clearHistory() with zero writes sweeps all previously active resources while keeping unused fresh ones.
        _ = try store.clearHistory()
        XCTAssertEqual(try store.maintain(now: S.date(nowTS + 10)).resourcesDeleted, 2)
        assertRowCounts(store, metrics: 0, resources: 1)
        XCTAssertEqual(store.debugStats.cachedMetricCount, 0)
        try store.register(resource: S.resource, source: S.source)
        try S.writeOne(store, cpu, 0.6, at: nowTS + 20)
        try assertLatestValue(store, SeriesKey(metric: cpu.identity), equals: 0.6)
    }

    func testWatermarksPruneCutoffsAndLateBackfillPreserveRolledHistory() throws {
        // 1. Compaction watermarks skip already-compacted buckets and persist across restart.
        let wt0: TimeInterval = 10_000_020, t0: TimeInterval = 10_000_030, rawCutoff = t0 - 3_600
        try withPersistedFixture("stat3-watermark", write: { store, _, descriptor, _ -> MetricStore.DebugStats.TierTimestamps in
            try S.writeOne(store, descriptor, 10, at: wt0 - 600)
            XCTAssertTrue((try store.maintain(now: S.date(wt0)).rawToMinute) == 1 && store.debugStats.compactionWatermarks.raw != nil && store.debugStats.compactionWatermarks.minute != nil)
            assertNoCompaction(try store.maintain(now: S.date(wt0)))
            try S.writeOne(store, descriptor, 20, at: wt0 - 60)
            XCTAssertEqual(try store.maintain(now: S.date(wt0 + 120)).rawToMinute, 1)
            return store.debugStats.compactionWatermarks
        }, reopen: { reopened, _, _, key, expected in
            assertTiers(reopened.debugStats.compactionWatermarks, raw: expected.raw, minute: expected.minute)
            assertNoCompaction(try reopened.maintain(now: S.date(wt0 + 120)))
            try assertSeriesValues(reopened, key, from: wt0 - 1_000, to: wt0 + 200, resolution: .minute, equals: [10, 20])
        })
        // 2. Late backfill into pruned/partial buckets preserves rolled-up minute/hour history, and clearHistory resets cutoffs.
        let prunedMin: TimeInterval = 9_992_820, partialMin: TimeInterval = 9_996_420, intactMin: TimeInterval = 9_996_480, prunedHour: TimeInterval = 9_896_400
        func assertRolled(_ store: MetricStore, _ key: SeriesKey, intactValue: Double) throws {
            try assertSeries(store, key, from: prunedMin, to: intactMin, resolution: .minute, equals: [(prunedMin, 20), (partialMin, 20), (intactMin, intactValue)])
            try assertSeries(store, key, from: prunedHour, to: prunedHour, resolution: .hour, equals: [(prunedHour, 200)])
        }
        try withPersistedFixture("stat3-late-backfill", write: { store, _, descriptor, key in
            try S.writePoints(store, descriptor, [(prunedMin + 10, 10), (prunedMin + 20, 30), (partialMin + 5, 10), (partialMin + 20, 30), (intactMin + 10, 10), (prunedHour + 10, 100), (prunedHour + 20, 300)])
            try store.maintain(now: S.date(t0))
            assertTiers(store.debugStats.pruneCutoffs, raw: rawCutoff, minute: t0 - 86_400)
            try assertRolled(store, key, intactValue: 10)
        }, reopen: { reopened, _, descriptor, key, _ in
            assertTiers(reopened.debugStats.pruneCutoffs, raw: rawCutoff, minute: t0 - 86_400)
            try S.writePoints(reopened, descriptor, [(prunedMin + 30, 999), (partialMin + 25, 999), (prunedHour + 30, 999), (intactMin + 20, 30)])
            try reopened.maintain(now: S.date(t0 + 60))
            try assertRolled(reopened, key, intactValue: 20)
        })
        try withPersistedFixture("stat3-clear-prune-cutoffs", write: { store, _, descriptor, _ in
            try S.writeOne(store, descriptor, 0.5, at: 10_000_000 - 300)
            try store.maintain(now: S.date(10_000_000))
            XCTAssertTrue(store.debugStats.pruneCutoffs.raw != nil && store.debugStats.pruneCutoffs.minute != nil)
            try store.clearHistory()
            assertTiers(store.debugStats.pruneCutoffs, raw: nil, minute: nil)
        }, reopen: { reopened, _, descriptor, key, _ in
            assertTiers(reopened.debugStats.pruneCutoffs, raw: nil, minute: nil)
            try S.writeOne(reopened, descriptor, 0.75, at: 5_000_000)
            XCTAssertEqual(try reopened.maintain(now: S.date(5_000_600)).rawToMinute, 1)
            try assertSeriesValues(reopened, key, from: 4_999_000, to: 5_001_000, resolution: .minute, equals: [0.75])
        })
        // 3. Late raw backfill in pruned raw window skips rewinding minute-to-hour watermark, while unpruned late sample rewinds both.
        let (store, descriptor, key) = try S.openCPUFixture(), oldHour: TimeInterval = 9_986_400
        try S.writePoints(store, descriptor, [(oldHour + 10, 10), (oldHour + 70, 30)])
        let initial = try store.maintain(now: S.date(t0)), watermarksBefore = store.debugStats.compactionWatermarks
        XCTAssertEqual(initial.rawToMinute, 2)
        XCTAssertEqual(initial.minuteToHour, 1)
        XCTAssertGreaterThan(try XCTUnwrap(watermarksBefore.minute), oldHour)
        try S.writeOne(store, descriptor, 999, at: oldHour + 20)
        assertTiers(store.debugStats.compactionWatermarks, raw: watermarksBefore.raw, minute: watermarksBefore.minute)
        assertNoCompaction(try store.maintain(now: S.date(t0)))
        try assertSeries(store, key, from: oldHour, to: oldHour, resolution: .hour, equals: [(oldHour, 20)])
        let longRawPolicy = RetentionPolicy(rawWindow: 6 * 3_600, minuteWindow: 86_400, hourWindow: 7 * 86_400)
        let (store2, desc2, key2) = try S.openCPUFixture(), hour2: TimeInterval = 20_001_600, now2: TimeInterval = hour2 + 4 * 3_600
        try S.writeOne(store2, desc2, 10, at: hour2 + 10)
        try store2.maintain(now: S.date(now2), policy: longRawPolicy)
        try S.writeOne(store2, desc2, 30, at: hour2 + 70)
        let recomputed = try store2.maintain(now: S.date(now2), policy: longRawPolicy)
        XCTAssertTrue(recomputed.rawToMinute > 0 && recomputed.minuteToHour > 0)
        try assertSeries(store2, key2, from: hour2, to: hour2, resolution: .hour, equals: [(hour2, 20)])
    }

    func testAutoVacuumLifecycleAndLegacyNoneUpgradeWithContention() throws {
        let incURL = S.tempStoreURL("stat3-inc-vacuum", in: self), (store, descriptor, _) = try S.openCPUFixture(path: incURL.path)
        XCTAssertEqual([store.debugStats.autoVacuumMode, Int64(store.debugStats.optimizeCount)], [2, 1])
        let openTS = Date().timeIntervalSince1970 + 10, longPolicy = RetentionPolicy(rawWindow: 20_000)
        try S.writeSeries(store, descriptor, count: 10_000, start: openTS - 10_000, value: Self.rampValue)
        XCTAssertEqual(try store.maintain(now: S.date(openTS + 30), policy: longPolicy).rawDeleted, 0)
        let pagesBeforePrune = store.debugStats.pageCount
        XCTAssertTrue(pagesBeforePrune > 20 && store.debugStats.optimizeCount == 1)
        try store.maintain(now: S.date(openTS + 120), policy: longPolicy)
        XCTAssertEqual(store.debugStats.optimizeCount, 1)
        XCTAssertEqual(try store.maintain(now: S.date(openTS + MetricStore.optimizeInterval + 100)).rawDeleted, 10_000)
        let afterPrune = store.debugStats
        XCTAssertLessThan(afterPrune.pageCount, pagesBeforePrune)
        XCTAssertEqual([afterPrune.freelistCount, S.walBytes(for: incURL), Int64(afterPrune.optimizeCount)], [0, 0, 2])
        // Small steady-state rolling deletes (< 25% freelist) skip incremental_vacuum so freed pages are reused in place.
        let rollingURL = S.tempStoreURL("stat3-rolling-freelist", in: self)
        let (rollingStore, rollingDesc, _) = try S.openCPUFixture(path: rollingURL.path)
        defer { rollingStore.close() }
        let rollingBase: TimeInterval = 50_000_000
        try S.writeSeries(rollingStore, rollingDesc, count: 10_000, start: rollingBase - 10_000, value: Self.rampValue)
        let pagesBeforeRolling = rollingStore.debugStats.pageCount
        let rollingPruned = try rollingStore.maintain(now: S.date(rollingBase), policy: RetentionPolicy(rawWindow: 9_000))
        let afterRolling = rollingStore.debugStats
        XCTAssertTrue(rollingPruned.rawDeleted == 1_000 && afterRolling.freelistCount > 0 && afterRolling.pageCount >= pagesBeforeRolling,
                      "steady-state ~10% prune should keep freelist pages for in-place reuse instead of relocating pages")
        for _ in 0..<2 {
            store.close()
            XCTAssertEqual(store.debugStats.optimizeCount, 3)
        }
        let (url, legacyDesc, key) = try S.persistedCPUFixture("stat3-legacy-autovacuum", in: self)
        try S.withPersistedStore(at: url) { try S.writeOne($0, legacyDesc, 0.42, at: Date().timeIntervalSince1970 - 60) }
        func reopenFromNone(_ label: String, lock: () throws -> SQLiteDatabase? = { nil }, verify: (MetricStore, SQLiteDatabase?) throws -> Void) throws {
            let rawDB = try SQLiteDatabase(path: url.path)
            defer { rawDB.close() }
            try rawDB.execute("PRAGMA auto_vacuum=NONE; VACUUM;")
            XCTAssertEqual(rawDB.autoVacuumMode, 0)
            let holder = try lock()
            defer { holder?.close() }
            try assertFast(label) { try S.withReopenedStore(at: url) { try verify($0, holder) } }
        }
        try reopenFromNone("uncontended legacy upgrade") { reopened, _ in
            XCTAssertTrue(reopened.debugStats.autoVacuumMode == 2 && !reopened.debugStats.hasPendingAutoVacuumUpgrade && S.walBytes(for: url) == 0)
            try assertLatestValue(reopened, key, equals: 0.42)
        }
        try reopenFromNone("reader snapshot must not stall open", lock: {
            let (reader, rowCount) = try S.openReaderSnapshot(at: url)
            XCTAssertEqual(rowCount, 1)
            return reader
        }) { reopened, reader in
            XCTAssertTrue(reopened.debugStats.autoVacuumMode == 2 && reopened.debugStats.hasPendingWALTruncate)
            try releaseAndDrainWAL(try XCTUnwrap(reader), on: reopened, url: url, now: Date())
        }
        try reopenFromNone("contended writer must not stall open", lock: {
            let blocker = try SQLiteDatabase(path: url.path)
            try blocker.execute("BEGIN IMMEDIATE;")
            return blocker
        }) { reopened, blocker in
            XCTAssertTrue(reopened.debugStats.autoVacuumMode == 0 && reopened.debugStats.hasPendingAutoVacuumUpgrade)
            try assertLatestValue(reopened, key, equals: 0.42)
            try releaseAndDrainWAL(try XCTUnwrap(blocker), on: reopened, url: url, now: Date())
            XCTAssertTrue(reopened.debugStats.autoVacuumMode == 2 && !reopened.debugStats.hasPendingAutoVacuumUpgrade)
        }
    }

    func testWriteMaintainAndQueryRejectInvalidInputs() throws {
        let (store, descriptor, key) = try S.openCPUFixture(), validSample = try S.sample(descriptor, 0.5, at: 1_000)
        for badInterval in [TimeInterval.nan, .infinity, -.infinity, 0, -5] { assertInvalidData("\(badInterval)") { try store.write(SampleBatch(descriptors: [descriptor], samples: [validSample], expectedIntervals: [key: badInterval])) } }
        for hugeTimestamp in [1e20, -1e20] { assertInvalidData("\(hugeTimestamp)") { try store.write(SampleBatch(descriptors: [descriptor], samples: [try S.sample(descriptor, 0.5, at: hugeTimestamp)])) } }
        try assertLatestValue(store, key, equals: nil)

        let nowTS: TimeInterval = 10_000_000
        try S.writeOne(store, descriptor, 0.42, at: nowTS + 60)
        for badNow in [TimeInterval.nan, .infinity, -.infinity, 1e20, -1e20] { assertInvalidData("now=\(badNow)") { try store.maintain(now: Date(timeIntervalSinceReferenceDate: badNow)) } }
        for policy in [
            RetentionPolicy(rawWindow: -1), RetentionPolicy(minuteWindow: -60), RetentionPolicy(hourWindow: -3_600),
            RetentionPolicy(rawToMinuteDelay: -10), RetentionPolicy(minuteToHourDelay: -10), RetentionPolicy(rawWindow: .nan),
            RetentionPolicy(minuteWindow: .infinity), RetentionPolicy(hourWindow: -.infinity), RetentionPolicy(rawToMinuteDelay: .nan), RetentionPolicy(minuteToHourDelay: .infinity),
        ] { assertInvalidData("\(policy)") { try store.maintain(now: S.date(nowTS), policy: policy) } }
        try assertLatestValue(store, key, equals: 0.42)
        assertTiers(store.debugStats.compactionWatermarks, raw: nil, minute: nil)
        assertTiers(store.debugStats.pruneCutoffs, raw: nil, minute: nil)

        let (qStore, qDesc, qKey) = try S.openCPUFixture()
        try S.writePoints(qStore, qDesc, [(1_000, 1), (1_010, 2), (1_020, 3)])
        for limit in [0, -5] { XCTAssertTrue(try qStore.recentSeries(since: S.date(900), maximumPointsPerSeries: limit).isEmpty) }
        for nonFinite in Self.nonFiniteDates {
            XCTAssertTrue(try qStore.recentSeries(since: nonFinite, maximumPointsPerSeries: 10).isEmpty
                          && qStore.series(for: qKey, from: nonFinite, to: S.date(2_000)).isEmpty
                          && qStore.series(for: qKey, from: S.date(0), to: nonFinite).isEmpty)
        }
        XCTAssertTrue(try qStore.series(for: qKey, from: S.date(2_000), to: S.date(1_000)).isEmpty)
        try assertSeriesValues(qStore, qKey, from: 1_000, to: 1_020, equals: [1, 2, 3])
        XCTAssertEqual(
            try qStore.recentSeries(since: Date(timeIntervalSince1970: -.greatestFiniteMagnitude)).first?.points.map(\.value),
            [1, 2, 3]
        )
    }

    func testActiveSeriesReturnsRolledUpAndUnflushedSeriesSinceCutoff() throws {
        let (store, cpu, _) = try S.openCPUFixture(), nowTS: TimeInterval = 40_000_000
        let rolledAttr: MetricAttributes = ["tier": "rolled"], liveAttr: MetricAttributes = ["tier": "live"]
        let rolledKey = SeriesKey(metric: cpu.identity, attributes: rolledAttr), liveKey = SeriesKey(metric: cpu.identity, attributes: liveAttr)
        for (ts, attr, interval) in [(nowTS - 10 * 86_400, ["tier": "expired"] as MetricAttributes, 2.0), (nowTS - 6 * 3_600, rolledAttr, 5.0)] {
            try S.writeOne(store, cpu, ts == nowTS - 6 * 3_600 ? 0.4 : 0.2, at: ts, attributes: attr, interval: interval)
        }
        try store.maintain(now: S.date(nowTS))
        try S.writePoints(store, cpu, [(nowTS - 15, 0.6), (nowTS - 5, 0.8)], attributes: liveAttr, interval: 1)
        let dayActive = try store.activeSeries(since: S.date(nowTS - 86_400)), rolledMeta = try XCTUnwrap(dayActive.first { $0.key == rolledKey })
        XCTAssertTrue(Set(dayActive.map(\.key)) == [rolledKey, liveKey] && rolledMeta.descriptor == cpu && rolledMeta.expectedInterval == 5)
        let recentActive = try store.activeSeries(since: S.date(nowTS - 10))
        XCTAssertTrue(recentActive.map(\.key) == [liveKey] && recentActive.first?.lastSeen == S.date(nowTS - 5))
        for badDate in Self.nonFiniteDates { XCTAssertTrue(try store.activeSeries(since: badDate).isEmpty) }
        try store.clearHistory()
        XCTAssertTrue(try store.activeSeries(since: S.date(0)).isEmpty)
        store.close()
        XCTAssertThrowsError(try store.activeSeries(since: S.date(0))) { XCTAssertEqual($0 as? StoreError, .closed) }
    }

    func testUnsupportedSchemaVersionThrowsWithoutQuarantining() throws {
        let (url, descriptor, _) = try S.persistedCPUFixture("stat3-unsupported-schema", in: self)
        try S.withPersistedStore(at: url) { try S.writeOne($0, descriptor, 0.5, at: 1_000) }

        let rawDB = try SQLiteDatabase(path: url.path)
        try rawDB.execute("UPDATE meta SET value = '2' WHERE key = 'schema_version'")
        rawDB.close()

        XCTAssertThrowsError(try MetricStore(url: url)) { error in
            XCTAssertEqual(error as? StoreError, .unsupportedSchema(2))
            XCTAssertTrue(String(describing: error).contains("2"))
        }
        // Unsupported future schema must not be quarantined or overwritten.
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let siblings = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        XCTAssertFalse(siblings.contains { $0.hasPrefix(url.lastPathComponent + ".corrupt-") })
    }

    func testWALOnlyCorruptionRecoversCleanlyWithValidMainDatabase() throws {
        let (url, descriptor, key) = try S.persistedCPUFixture("stat3-corrupt-wal", in: self)
        try S.withPersistedStore(at: url) { try S.writeOne($0, descriptor, 0.42, at: 1_000) }
        XCTAssertEqual(S.walBytes(for: url), 0, "main database must be cleanly checkpointed first")

        // 1. Garbage `-wal` sidecar beside an intact main DB file recovers cleanly.
        try Data(repeating: 0xDE, count: 4_096).write(to: URL(fileURLWithPath: url.path + "-wal"))
        XCTAssertGreaterThan(S.walBytes(for: url), 0)

        let recovered = try MetricStore(url: url)
        if let quarantined = recovered.quarantinedCorruptPath {
            addTeardownBlock { S.removeSQLiteFiles(atPath: quarantined) }
            try recovered.register(source: S.source, kind: "local")
            try recovered.register(resource: S.resource, source: S.source)
        } else {
            // SQLite ignored the invalid WAL header and preserved the checkpointed main DB.
            try assertLatestValue(recovered, key, equals: 0.42)
        }
        try S.writeOne(recovered, descriptor, 0.91, at: 2_000)
        try assertLatestValue(recovered, key, equals: 0.91)
        recovered.close()

        // 2. Active uncheckpointed `-wal` with corrupted frame bytes recovers cleanly on reopen.
        let mainBeforeCrash = try Data(contentsOf: url)
        let store2 = try MetricStore(url: url)
        let (reader, _) = try S.openReaderSnapshot(at: url)
        try S.writeOne(store2, descriptor, 0.99, at: 3_000)
        store2.close() // Reader holds snapshot so the write stays uncheckpointed in `-wal`.
        let walURL = URL(fileURLWithPath: url.path + "-wal")
        var walData = try Data(contentsOf: walURL)
        try S.closeReader(reader)
        XCTAssertGreaterThan(walData.count, 64)
        for offset in 32..<min(walData.count, 128) { walData[offset] ^= 0xFF }
        // Simulate a crash snapshot: main DB prior to checkpoint + corrupted uncheckpointed `-wal`.
        try mainBeforeCrash.write(to: url)
        try walData.write(to: walURL)
        try? FileManager.default.removeItem(atPath: url.path + "-shm")

        let recovered2 = try MetricStore(url: url)
        defer { recovered2.close() }
        if let quarantined = recovered2.quarantinedCorruptPath {
            addTeardownBlock { S.removeSQLiteFiles(atPath: quarantined) }
            try recovered2.register(source: S.source, kind: "local")
            try recovered2.register(resource: S.resource, source: S.source)
        } else {
            try assertLatestValue(recovered2, key, equals: 0.91)
        }
        try S.writeOne(recovered2, descriptor, 0.95, at: 4_000)
        try assertLatestValue(recovered2, key, equals: 0.95)
    }

    func testConcurrentReadersAndWritersStressTest() async throws {
        let (url, descriptor, key) = try S.persistedCPUFixture("stat3-concurrent-stress", in: self)
        let store = try S.openStore(at: url)
        defer { store.close() }
        let readerStore = try MetricStore(url: url)
        defer { readerStore.close() }

        let totalWrites = 40
        try await withThrowingTaskGroup(of: Void.self) { group in
            // Concurrent writer hammering the primary store while maintaining periodically.
            group.addTask {
                for step in 1...totalWrites {
                    let ts = 10_000.0 + Double(step)
                    try S.writeOne(store, descriptor, Double(step) / 100.0, at: ts)
                    if step.isMultiple(of: 10) {
                        _ = try store.maintain(now: S.date(ts + 5))
                    }
                }
            }
            // Concurrent same-instance readers exercising the serial queue under write load.
            for _ in 0..<2 {
                group.addTask {
                    for _ in 0..<totalWrites {
                        _ = try store.latest(for: key)
                        _ = try store.series(for: key, from: S.date(9_000), to: S.date(20_000))
                        _ = try store.activeSeries(since: S.date(9_000))
                    }
                }
            }
            // Concurrent cross-connection WAL reader verifying isolation without SQLITE_BUSY failures.
            group.addTask {
                var maxObserved = 0.0
                for _ in 0..<totalWrites {
                    if let latest = try readerStore.latest(for: key) {
                        XCTAssertGreaterThanOrEqual(latest.point.value, maxObserved)
                        maxObserved = latest.point.value
                    }
                    _ = try readerStore.recentSeries(since: S.date(9_000))
                }
            }
            try await group.waitForAll()
        }

        try assertLatestValue(store, key, equals: Double(totalWrites) / 100.0)
        XCTAssertEqual(try store.series(for: key, from: S.date(9_000), to: S.date(20_000)).count, totalWrites)
        try assertLatestValue(readerStore, key, equals: Double(totalWrites) / 100.0)
    }

    func testReaderConnectionServesAllQueriesDuringBlockedMaintenanceAndDoesNotPinWAL() async throws {
        let (url, cpu, cpuKey) = try S.persistedCPUFixture("stat3-concurrent-reader", in: self)
        let coreAttrs: MetricAttributes = ["core": "0"]
        let coreKey = SeriesKey(metric: cpu.identity, attributes: coreAttrs)
        let nowTS: TimeInterval = 50_000_000

        try S.withPersistedStore(at: url) { store in
            try S.writePoints(store, cpu, [(nowTS - 120, 0.2), (nowTS - 60, 0.4)], interval: 2)
            try S.writePoints(store, cpu, [(nowTS - 90, 0.3), (nowTS - 30, 0.7)], attributes: coreAttrs, interval: 5)
        }
        // Force legacy auto_vacuum=NONE so maintain() invokes vacuumOverride while holding the writer queue.
        let rawDB = try SQLiteDatabase(path: url.path)
        try rawDB.execute("PRAGMA auto_vacuum=NONE; VACUUM;")
        rawDB.close()

        let blocker = try SQLiteDatabase(path: url.path)
        try blocker.execute("BEGIN IMMEDIATE;")
        let store = try MetricStore(url: url)
        defer { store.close() }
        XCTAssertTrue(store.debugStats.hasPendingAutoVacuumUpgrade)
        try S.closeReader(blocker)

        // Write an unflushed update (within seriesMetadataFlushInterval) so reader must merge committed cache.
        try S.writeOne(store, cpu, 0.85, at: nowTS - 10, interval: 2)

        let maintainEntered = DispatchSemaphore(value: 0)
        let releaseMaintain = DispatchSemaphore(value: 0)
        store.setVacuumOverride {
            maintainEntered.signal()
            _ = releaseMaintain.wait(timeout: .now() + 5)
            return false
        }

        let maintainTask = Task.detached { try store.maintain(now: S.date(nowTS)) }
        XCTAssertEqual(maintainEntered.wait(timeout: .now() + 2), .success, "maintain() must enter blocked vacuumOverride")

        // While the writer queue is completely blocked in maintain(), all 6 read APIs must succeed via readQueue.
        try assertFast("read queries must not block behind maintain()") {
            let latest = try XCTUnwrap(store.latest(for: cpuKey))
            XCTAssertEqual(latest.point.value, 0.85, accuracy: 0.0001)
            XCTAssertEqual(latest.metadata.lastSeen, S.date(nowTS - 10))
            XCTAssertEqual(try store.series(for: cpuKey, from: S.date(nowTS - 200), to: S.date(nowTS)).count, 3)
            let active = try store.activeSeries(since: S.date(nowTS - 20))
            XCTAssertEqual(active.map(\.key), [cpuKey])
            let recent = try store.recentSeries(since: S.date(nowTS - 200))
            XCTAssertEqual(Set(recent.map(\.key)), [cpuKey, coreKey])
            XCTAssertEqual(recent.first { $0.key == cpuKey }?.points.map(\.value), [0.2, 0.4, 0.85])
            XCTAssertEqual(recent.first { $0.key == coreKey }?.points.map(\.value), [0.3, 0.7])
            XCTAssertEqual(try store.metadata(for: cpuKey)?.lastSeen, S.date(nowTS - 10))
            XCTAssertEqual(try store.descriptor(for: cpu.identity), cpu)
        }

        releaseMaintain.signal()
        _ = try await maintainTask.value
        store.setVacuumOverride(nil)

        // Idle reader connection must not pin the WAL on maintain(), clearHistory(), or close().
        try S.writeSeries(store, cpu, count: 200, start: nowTS + 10)
        XCTAssertGreaterThan(S.walBytes(for: url), 0)
        _ = try store.maintain(now: S.date(nowTS + 10_000))
        XCTAssertTrue(!store.debugStats.hasPendingWALTruncate && S.walBytes(for: url) == 0)

        try S.writeSeries(store, cpu, count: 100, start: nowTS + 20_000)
        XCTAssertGreaterThan(S.walBytes(for: url), 0)
        _ = try store.clearHistory()
        XCTAssertTrue(!store.debugStats.hasPendingWALTruncate && S.walBytes(for: url) == 0)

        try S.writeSeries(store, cpu, count: 50, start: nowTS + 30_000)
        XCTAssertGreaterThan(S.walBytes(for: url), 0)
        store.close()
        XCTAssertEqual(S.walBytes(for: url), 0)
        XCTAssertThrowsError(try store.latest(for: cpuKey)) { XCTAssertEqual($0 as? StoreError, .closed) }
    }

    func testSustainedConcurrentReadersDuringMultiBatchWriteAndMaintenanceCycles() async throws {
        let (url, cpu, _) = try S.persistedCPUFixture("stat3-sustained-rw-maintain", in: self)
        let store = try S.openStore(at: url)
        defer { store.close() }

        let seriesCount = 5, batches = 20, pointsPerSeriesPerBatch = 5
        let baseTS: TimeInterval = 60_000_000, stepSeconds: TimeInterval = 10
        let keys: [SeriesKey] = (0..<seriesCount).map {
            SeriesKey(metric: cpu.identity, attributes: ["core": "\($0)"])
        }
        let policy = RetentionPolicy(rawWindow: 600, minuteWindow: 86_400, hourWindow: 7 * 86_400, rawToMinuteDelay: 120, minuteToHourDelay: 7_200)

        // Seed one initial point per series so concurrent readers always observe valid series metadata immediately.
        let seedSamples = try (0..<seriesCount).map { idx in
            try S.sample(cpu, Double(idx) * 0.01, at: baseTS, attributes: ["core": "\(idx)"])
        }
        try S.write(store, descriptor: cpu, samples: seedSamples, interval: stepSeconds)

        let writerDone = OSAllocatedUnfairLock<Bool>(initialState: false)
        let clock = ContinuousClock()
        let start = clock.now

        let readerIterations: [Int] = try await withThrowingTaskGroup(of: Int.self) { group in
            // Writer + periodic maintenance task.
            group.addTask {
                defer { writerDone.withLock { $0 = true } }
                for batchIndex in 0..<batches {
                    var samples: [Sample] = []
                    samples.reserveCapacity(seriesCount * pointsPerSeriesPerBatch)
                    var intervals: [SeriesKey: TimeInterval] = [:]
                    for pointInBatch in 0..<pointsPerSeriesPerBatch {
                        let globalStep = batchIndex * pointsPerSeriesPerBatch + pointInBatch + 1
                        let ts = baseTS + Double(globalStep) * stepSeconds
                        for seriesIndex in 0..<seriesCount {
                            let val = Double(globalStep) + Double(seriesIndex) * 0.1
                            let sample = try S.sample(cpu, val, at: ts, attributes: ["core": "\(seriesIndex)"])
                            samples.append(sample)
                            intervals[sample.series] = stepSeconds
                        }
                    }
                    try store.write(SampleBatch(descriptors: [cpu], samples: samples, expectedIntervals: intervals))
                    if (batchIndex + 1).isMultiple(of: 4) {
                        let currentMaxTS = baseTS + Double((batchIndex + 1) * pointsPerSeriesPerBatch) * stepSeconds
                        _ = try store.maintain(now: S.date(currentMaxTS), policy: policy)
                    }
                }
                return 0
            }

            // Two sustained concurrent reader tasks exercising all read APIs across writes & maintenance.
            for readerIndex in 0..<2 {
                group.addTask {
                    var lastObservedTS = [TimeInterval](repeating: baseTS, count: seriesCount)
                    var iterations = 0
                    while !writerDone.withLock({ $0 }) || iterations < 25 {
                        let targetIdx = (iterations + readerIndex) % seriesCount
                        let key = keys[targetIdx]
                        let latest = try XCTUnwrap(store.latest(for: key))
                        let observedTS = latest.point.timestamp.timeIntervalSince1970
                        XCTAssertGreaterThanOrEqual(observedTS, lastObservedTS[targetIdx], "latest timestamp must not regress")
                        lastObservedTS[targetIdx] = observedTS

                        let rawPoints = try store.series(for: key, from: S.date(baseTS), to: S.date(baseTS + 5_000), resolution: .raw)
                        XCTAssertFalse(rawPoints.isEmpty)
                        _ = try store.series(for: key, from: S.date(baseTS), to: S.date(baseTS + 5_000), resolution: .minute)

                        if iterations.isMultiple(of: 5) {
                            let active = try store.activeSeries(since: S.date(baseTS))
                            XCTAssertEqual(active.count, seriesCount)
                            let recent = try store.recentSeries(since: S.date(baseTS), maximumPointsPerSeries: 200)
                            XCTAssertEqual(recent.count, seriesCount)
                            XCTAssertNotNil(try store.metadata(for: key))
                            XCTAssertEqual(try store.descriptor(for: cpu.identity), cpu)
                        }
                        iterations += 1
                    }
                    return iterations
                }
            }

            var counts: [Int] = []
            for try await count in group where count > 0 { counts.append(count) }
            return counts
        }

        let elapsed = start.duration(to: clock.now)
        XCTAssertLessThan(elapsed, .seconds(2), "sustained concurrent read/write/maintain workload took \(elapsed)")
        XCTAssertEqual(readerIterations.count, 2)
        for count in readerIterations { XCTAssertGreaterThanOrEqual(count, 25) }

        let finalStep = batches * pointsPerSeriesPerBatch
        let finalTS = baseTS + Double(finalStep) * stepSeconds
        for seriesIndex in 0..<seriesCount {
            let key = keys[seriesIndex]
            let latest = try XCTUnwrap(store.latest(for: key))
            XCTAssertEqual(latest.point.timestamp, S.date(finalTS))
            XCTAssertEqual(latest.point.value, Double(finalStep) + Double(seriesIndex) * 0.1, accuracy: 1e-6)
            let minutePoints = try store.series(for: key, from: S.date(baseTS), to: S.date(finalTS), resolution: .minute)
            XCTAssertFalse(minutePoints.isEmpty, "maintenance cycles must have compacted minute rollups")
        }

        // Final maintenance after readers stop must cleanly truncate the WAL.
        _ = try store.maintain(now: S.date(finalTS + 60), policy: policy)
        XCTAssertFalse(store.debugStats.hasPendingWALTruncate)
        XCTAssertEqual(S.walBytes(for: url), 0)

        store.close()
        XCTAssertEqual(S.walBytes(for: url), 0)
    }
}
