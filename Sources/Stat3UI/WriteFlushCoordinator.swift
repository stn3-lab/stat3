import Foundation
import Stat3Model
import Stat3Sources
import Stat3Store

/// Single-storage pending write buffer: stores each `Sample` once in insertion order while
/// maintaining lightweight per-series index lists for fast `history()` merging.
struct PendingWriteBuffer {
    private(set) var descriptors: [MetricIdentity: MetricDescriptor] = [:]
    private(set) var samples: [Sample] = []
    private var indicesBySeries: [SeriesKey: [Int]] = [:]
    private(set) var expectedIntervals: [SeriesKey: TimeInterval] = [:]
    private(set) var oldestBufferedAt: Date?

    init() {}

    var isEmpty: Bool { samples.isEmpty }
    var sampleCount: Int { samples.count }
    var seriesKeys: Dictionary<SeriesKey, [Int]>.Keys { indicesBySeries.keys }

    mutating func append(
        descriptors newDescriptors: [MetricDescriptor], samples newSamples: [Sample],
        expectedIntervals newIntervals: [SeriesKey: TimeInterval], at now: Date
    ) {
        guard !newSamples.isEmpty else { return }
        if oldestBufferedAt == nil { oldestBufferedAt = now }
        for descriptor in newDescriptors { descriptors[descriptor.identity] = descriptor }
        let baseIndex = samples.count
        samples.append(contentsOf: newSamples)
        for (offset, sample) in newSamples.enumerated() {
            indicesBySeries[sample.series, default: []].append(baseIndex + offset)
        }
        for (key, interval) in newIntervals { expectedIntervals[key] = interval }
    }

    mutating func clampOldest(to now: Date) {
        if let oldest = oldestBufferedAt, now < oldest { oldestBufferedAt = now }
    }

    func points(for key: SeriesKey, from start: Date, to end: Date) -> [StoredPoint] {
        guard start <= end, let indices = indicesBySeries[key], !indices.isEmpty else { return [] }
        var result: [StoredPoint] = []
        result.reserveCapacity(indices.count)
        for index in indices {
            let sample = samples[index]
            guard case .scalar(let value) = sample.value, sample.timestamp >= start, sample.timestamp <= end else { continue }
            result.append(StoredPoint(timestamp: sample.timestamp, value: value))
        }
        return result
    }

    mutating func trim(to limit: Int) {
        guard limit > 0, samples.count > limit else { return }
        let excess = samples.count - limit
        let externalCount = samples.reduce(0) { $0 + ($1.series.metric.source != "local" ? 1 : 0) }
        var externalToDrop = min(excess, externalCount)
        var localToDrop = excess - externalToDrop
        var kept: [Sample] = []
        kept.reserveCapacity(limit)
        for sample in samples {
            if sample.series.metric.source != "local" {
                if externalToDrop > 0 {
                    externalToDrop -= 1
                    continue
                }
            } else if localToDrop > 0 {
                localToDrop -= 1
                continue
            }
            kept.append(sample)
        }
        samples = kept
        indicesBySeries.removeAll(keepingCapacity: true)
        var activeMetrics: Set<MetricIdentity> = [], activeSeries: Set<SeriesKey> = []
        for (index, sample) in samples.enumerated() {
            indicesBySeries[sample.series, default: []].append(index)
            activeMetrics.insert(sample.series.metric)
            activeSeries.insert(sample.series)
        }
        descriptors = descriptors.filter { activeMetrics.contains($0.key) }
        expectedIntervals = expectedIntervals.filter { activeSeries.contains($0.key) }
    }

    mutating func clear() {
        descriptors.removeAll(keepingCapacity: true)
        samples.removeAll(keepingCapacity: true)
        indicesBySeries.removeAll(keepingCapacity: true)
        expectedIntervals.removeAll(keepingCapacity: true)
        oldestBufferedAt = nil
    }
}

/// Manages batched SQLite writes, source/resource registration caching, failure backoff,
/// periodic retention maintenance, and pending-plus-disk raw history stitching.
struct WriteFlushCoordinator {
    private struct ResourceKey: Hashable { let source: SourceID, resource: ResourceID }
    private static let minimumFailedFlushRetryInterval: TimeInterval = 30
    private static let minimumAutomaticFlushIntervalCap: TimeInterval = 30

    let maintenanceInterval: TimeInterval
    let writeFlushInterval: TimeInterval
    let writeFlushSampleThreshold: Int
    let maximumPendingWriteSamples: Int
    let maximumExternalSeries: Int
    let retentionPolicy: RetentionPolicy
    let defaultSourceKind: SourceKind

    private(set) var buffer = PendingWriteBuffer()
    private var registeredSources: Set<SourceID> = [], registeredResources: Set<ResourceKey> = []
    private var batchesSinceMaintenance = 0, lastMaintenanceAt: Date = .distantPast, lastFailedFlushAt: Date?, lastFlushAt: Date?
    private(set) var storeRegisterCalls = 0, storeFlushCalls = 0, storeFlushAttempts = 0, storeMaintenanceCalls = 0

    init(
        maintenanceInterval: TimeInterval, writeFlushInterval: TimeInterval,
        writeFlushSampleThreshold: Int, maximumPendingWriteSamples: Int,
        maximumExternalSeries: Int, retentionPolicy: RetentionPolicy,
        defaultSourceKind: SourceKind
    ) {
        self.maintenanceInterval = maintenanceInterval
        self.writeFlushInterval = writeFlushInterval
        self.writeFlushSampleThreshold = writeFlushSampleThreshold
        self.maximumPendingWriteSamples = maximumPendingWriteSamples
        self.maximumExternalSeries = maximumExternalSeries
        self.retentionPolicy = retentionPolicy
        self.defaultSourceKind = defaultSourceKind
    }

    var pendingWriteSampleCount: Int { buffer.sampleCount }
    private var minimumAutomaticFlushInterval: TimeInterval {
        writeFlushInterval > 0 ? min(writeFlushInterval, Self.minimumAutomaticFlushIntervalCap) : 0
    }
    private var failedFlushRetryInterval: TimeInterval {
        writeFlushInterval > 0 ? max(writeFlushInterval, Self.minimumFailedFlushRetryInterval) : Self.minimumFailedFlushRetryInterval
    }

    mutating func clearBuffer() {
        buffer.clear()
        lastFailedFlushAt = nil
    }

    mutating func clearAllState() {
        clearBuffer()
        lastFlushAt = nil
        registeredSources.removeAll()
        registeredResources.removeAll()
    }

    mutating func enqueueAndFlushIfNeeded(
        _ batch: SourceBatch, knownDescriptors: [MetricIdentity: MetricDescriptor],
        into store: MetricStore, now: Date, storeError: inout String?
    ) {
        guard !batch.samples.isEmpty else { return }
        let used = Set(batch.samples.map(\.series.metric))
        var batchDescriptors: [MetricDescriptor] = []
        batchDescriptors.reserveCapacity(used.count)
        var seen: Set<MetricIdentity> = []
        for descriptor in batch.descriptors where used.contains(descriptor.identity) {
            if seen.insert(descriptor.identity).inserted { batchDescriptors.append(descriptor) }
        }
        for identity in used where !seen.contains(identity) {
            if let cached = knownDescriptors[identity] { batchDescriptors.append(cached) }
        }
        buffer.clampOldest(to: now)
        buffer.append(descriptors: batchDescriptors, samples: batch.samples, expectedIntervals: batch.expectedIntervals, at: now)

        batchesSinceMaintenance += 1
        if now < lastMaintenanceAt { lastMaintenanceAt = now }
        if let failedAt = lastFailedFlushAt, now < failedAt { lastFailedFlushAt = now }
        if let flushedAt = lastFlushAt, now < flushedAt { lastFlushAt = now }
        let maintenanceDue = batchesSinceMaintenance >= AppCoordinator.maintenanceBatchThreshold
            && now.timeIntervalSince(lastMaintenanceAt) >= maintenanceInterval
        let retryBackoffActive = lastFailedFlushAt.map { now.timeIntervalSince($0) < failedFlushRetryInterval } ?? false
        let autoFlushCooldownActive = minimumAutomaticFlushInterval > 0
            && (lastFlushAt.map { now.timeIntervalSince($0) < minimumAutomaticFlushInterval } ?? false)
        let flushDue = maintenanceDue
            || (!retryBackoffActive && !autoFlushCooldownActive && (
                writeFlushInterval <= 0
                || buffer.sampleCount >= writeFlushSampleThreshold
                || (buffer.oldestBufferedAt.map { now.timeIntervalSince($0) >= writeFlushInterval } ?? false)
            ))

        if flushDue { _ = flush(into: store, at: now, storeError: &storeError) }
        if buffer.sampleCount > maximumPendingWriteSamples { buffer.trim(to: maximumPendingWriteSamples) }
        if maintenanceDue {
            (batchesSinceMaintenance, lastMaintenanceAt, storeMaintenanceCalls) = (0, now, storeMaintenanceCalls + 1)
            do {
                if try store.maintain(now: now, policy: retentionPolicy).resourcesDeleted > 0 { registeredResources.removeAll() }
            } catch { storeError = String(describing: error) }
        }
    }

    @discardableResult
    mutating func flush(into store: MetricStore, at now: Date = Date(), storeError: inout String?) -> Bool {
        guard !buffer.isEmpty else { return true }
        storeFlushAttempts += 1
        let descriptorsToWrite = Array(buffer.descriptors.values)
        let samples = buffer.samples
        let intervals = buffer.expectedIntervals
        do {
            do {
                try registerAndWrite(descriptors: descriptorsToWrite, samples: samples, expectedIntervals: intervals, into: store)
            } catch StoreError.unknownResource, StoreError.unknownSource {
                (registeredSources, registeredResources) = ([], [])
                try registerAndWrite(descriptors: descriptorsToWrite, samples: samples, expectedIntervals: intervals, into: store)
            }
            buffer.clear()
            lastFailedFlushAt = nil
            lastFlushAt = now
            storeFlushCalls += 1
            storeError = nil
            return true
        } catch {
            if Self.shouldRetainPendingWrites(after: error) {
                buffer.trim(to: maximumPendingWriteSamples)
                lastFailedFlushAt = now
            } else {
                buffer.clear()
                lastFailedFlushAt = nil
            }
            storeError = String(describing: error)
            return false
        }
    }

    func mergedPoints(
        in store: MetricStore, for key: SeriesKey, from start: Date, to end: Date, resolution: Resolution
    ) -> [StoredPoint] {
        let order: [Resolution] = resolution == .raw ? [.raw] : (resolution == .minute ? [.minute, .raw] : [.hour, .minute, .raw])
        var stitched: [StoredPoint] = [], cursor = start
        for candidate in order where cursor <= end {
            let diskPoints = (try? store.series(for: key, from: cursor, to: end, resolution: candidate)) ?? []
            if candidate == .raw {
                let pending = buffer.points(for: key, from: cursor, to: end)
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

    private mutating func registerAndWrite(
        descriptors descriptorsToWrite: [MetricDescriptor], samples: [Sample],
        expectedIntervals: [SeriesKey: TimeInterval], into store: MetricStore
    ) throws {
        for descriptor in descriptorsToWrite {
            let id = descriptor.identity
            if !registeredSources.contains(id.source) {
                try store.register(source: id.source, kind: (id.source == "otlp" ? SourceKind.otlp : defaultSourceKind).rawValue)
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

    static func mergeRawPoints(disk: [StoredPoint], pending: [StoredPoint]) -> [StoredPoint] {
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
}
