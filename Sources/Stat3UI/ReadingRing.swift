import Foundation
import Stat3Charts
import Stat3Model
import Stat3Sources

/// The bounded, time-ordered points a series keeps in memory. It is the only place a sample enters
/// a chart: an older point is inserted in order, a repeated timestamp replaces its reading, and the
/// oldest point is dropped once the ring is full.
struct ReadingRing: RandomAccessCollection {
    private var buffer: [ChartPoint], head = 0
    private(set) var count: Int
    let capacity: Int
    /// Tracks an earlier timestamp seen after `latest` so a single stray late sample is tolerated
    /// without clobbering `latest`, while a genuine backward wall-clock step recovers on the next
    /// forward-progressing tick whether the ring is full or not.
    private var pendingBackward: ChartPoint?
    private(set) var orderedPoints: [ChartPoint]?

    var startIndex: Int { 0 }
    var endIndex: Int { count }
    var isEmpty: Bool { count == 0 }
    var isWrapped: Bool { head != 0 }
    var latest: ChartPoint? { count > 0 ? buffer[slot(count - 1)] : nil }
    var points: [ChartPoint] { count == 0 ? [] : (head == 0 ? buffer : (orderedPoints ?? buildOrderedPoints())) }

    private func buildOrderedPoints() -> [ChartPoint] {
        var ordered: [ChartPoint] = []
        ordered.reserveCapacity(count)
        ordered.append(contentsOf: buffer[head...])
        ordered.append(contentsOf: buffer[..<head])
        return ordered
    }

    /// Populates the wrapped-ring ordered cache once so unchanged 1 Hz snapshots reuse it in O(1).
    @discardableResult
    mutating func cachedPoints() -> [ChartPoint] {
        if head == 0 { return count == 0 ? [] : buffer }
        if let orderedPoints { return orderedPoints }
        let ordered = buildOrderedPoints()
        orderedPoints = ordered
        return ordered
    }

    init(capacity: Int, points: [ChartPoint] = []) {
        let cap = Swift.max(capacity, 2), seeded = points.count > cap ? Array(points.suffix(cap)) : points
        (self.capacity, self.buffer, self.count) = (cap, seeded, seeded.count)
    }

    subscript(position: Int) -> ChartPoint {
        precondition(position >= 0 && position < count, "ReadingRing index out of bounds")
        return buffer[slot(position)]
    }
    private func slot(_ offset: Int) -> Int { head + offset < capacity ? head + offset : head + offset - capacity }

    mutating func append(_ point: ChartPoint) {
        guard count > 0 else {
            (buffer, head, count, pendingBackward, orderedPoints) = ([point], 0, 1, nil, nil)
            return
        }
        let newestIndex = slot(count - 1), newest = buffer[newestIndex]
        if point.timestamp >= newest.timestamp {
            pendingBackward = nil
            if point.timestamp == newest.timestamp {
                guard point != newest else { return }
                orderedPoints = nil
                buffer[newestIndex] = point
            } else if count < capacity {
                orderedPoints = nil
                buffer.append(point)
                count += 1
            } else {
                orderedPoints = nil
                buffer[head] = point
                head = (head + 1) % capacity
            }
            return
        }
        var lo = 0, hi = count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if buffer[slot(mid)].timestamp < point.timestamp { lo = mid + 1 } else { hi = mid }
        }
        let targetSlot = slot(lo)
        if buffer[targetSlot].timestamp == point.timestamp {
            (pendingBackward, orderedPoints, buffer[targetSlot]) = (nil, nil, point)
            return
        }
        if let pending = pendingBackward, point.timestamp > pending.timestamp {
            (buffer, head, count, pendingBackward, orderedPoints) = ([pending, point], 0, 2, nil, nil)
            return
        }
        pendingBackward = point
        if lo == 0, count == capacity { return }
        if head != 0 { (buffer, head) = (points, 0) }
        orderedPoints = nil
        buffer.insert(point, at: lo)
        if buffer.count > capacity { buffer.removeFirst(buffer.count - capacity) }
        count = buffer.count
    }
}

/// One in-memory series: its ring, descriptor, and cached inferred cadence for undeclared sources.
struct SeriesState {
    var ring: ReadingRing, descriptor: MetricDescriptor
    private(set) var cachedObservedCadence: Cadence?
    var points: [ChartPoint] { ring.points }
    var latest: ChartPoint? { ring.latest }
    var needsOrderedPointsCache: Bool { ring.isWrapped && ring.orderedPoints == nil }

    init(ring: ReadingRing, descriptor: MetricDescriptor) {
        (self.ring, self.descriptor) = (ring, descriptor)
    }

    mutating func append(_ point: ChartPoint) {
        ring.append(point)
        cachedObservedCadence = nil
    }

    @discardableResult mutating func cachedPoints() -> [ChartPoint] { ring.cachedPoints() }

    /// Returns the declared cadence immediately, or computes and caches the observed cadence once per append.
    @discardableResult
    mutating func resolveCadence(declared: TimeInterval?) -> Cadence {
        if let declared, declared.isFinite, declared > 0 { return .declared(declared) }
        if let cachedObservedCadence { return cachedObservedCadence }
        let ordered = cachedPoints()
        let resolved = Cadence.resolve(declared: nil, spacings: Cadence.spacings(ordered.map(\.timestamp)))
        cachedObservedCadence = resolved
        return resolved
    }

    /// Non-mutating cadence read that hits `cachedObservedCadence` when warmed by the coordinator.
    func resolvedCadence(declared: TimeInterval?) -> Cadence {
        if let declared, declared.isFinite, declared > 0 { return .declared(declared) }
        if let cachedObservedCadence { return cachedObservedCadence }
        return Cadence.resolve(declared: nil, spacings: Cadence.spacings(points.map(\.timestamp)))
    }
}

extension SeriesKey {
    /// Deterministic total order across sources, resources, and canonical attributes.
    static func canonicalOrder(_ lhs: SeriesKey, _ rhs: SeriesKey) -> Bool {
        (lhs.metric.name.rawValue, lhs.metric.source.rawValue, lhs.metric.resource.rawValue, lhs.attributes.canonicalJSON)
            < (rhs.metric.name.rawValue, rhs.metric.source.rawValue, rhs.metric.resource.rawValue, rhs.attributes.canonicalJSON)
    }
}

/// Turns cumulative totals into the per-second rate a card draws. The first reading of a
/// series only sets the baseline, a total that went down restarted from zero so the increase is
/// the whole new reading, and negative totals are dropped instead of clamped to a fake zero.
struct CounterRateDifferencer {
    private struct Baseline {
        var value: Double, timestamp: Date, seenAt: Date
        /// Tracks an earlier timestamp seen after `timestamp` so a single out-of-order sample
        /// keeps the baseline, while a genuine backward clock step recovers on the next tick.
        var pendingBackward: (value: Double, timestamp: Date)?
    }

    private var baselines: [SeriesKey: Baseline] = [:]
    var count: Int { baselines.count }

    init() {}
    var externalCount: Int { baselines.keys.reduce(0) { $0 + ($1.metric.source != "local" ? 1 : 0) } }
    var activeIdentities: Set<MetricIdentity> { Set(baselines.keys.map(\.metric)) }

    mutating func rates(for input: SourceBatch, knownDescriptors: [MetricIdentity: MetricDescriptor] = [:], now: Date = Date()) -> SourceBatch {
        let batchDescriptors = Dictionary(input.descriptors.map { ($0.identity, $0) }, uniquingKeysWith: { _, latest in latest })
        func descriptor(for identity: MetricIdentity) -> MetricDescriptor? { batchDescriptors[identity] ?? knownDescriptors[identity] }
        guard input.samples.contains(where: { descriptor(for: $0.series.metric).map { $0.storesRate && $0.temporality == .cumulative } ?? false }) else { return input }
        var samples: [Sample] = []
        samples.reserveCapacity(input.samples.count)

        // Process in time order so a late batch never moves the baseline backwards.
        for sample in input.samples.sorted(by: { $0.timestamp < $1.timestamp }) {
            guard let descriptor = descriptor(for: sample.series.metric),
                  descriptor.storesRate, descriptor.temporality == .cumulative,
                  case .scalar(let total) = sample.value else {
                samples.append(sample)
                continue
            }
            guard total.isFinite, total >= 0 else { continue }
            guard var previous = baselines[sample.series] else {
                baselines[sample.series] = Baseline(value: total, timestamp: sample.timestamp, seenAt: now)
                continue
            }
            if sample.timestamp == previous.timestamp { continue }
            let reference: (value: Double, timestamp: Date)
            if sample.timestamp > previous.timestamp { reference = (previous.value, previous.timestamp) }
            else if let pending = previous.pendingBackward, sample.timestamp > pending.timestamp { reference = pending }
            else {
                previous.pendingBackward = (total, sample.timestamp)
                baselines[sample.series] = previous
                continue
            }
            let interval = sample.timestamp.timeIntervalSince(reference.timestamp), increase = total >= reference.value ? total - reference.value : total
            guard let rate = try? Sample(series: sample.series, timestamp: sample.timestamp, value: .scalar(increase / interval)) else { continue }
            samples.append(rate)
            baselines[sample.series] = Baseline(value: total, timestamp: sample.timestamp, seenAt: now)
        }
        return SourceBatch(descriptors: input.descriptors, samples: samples, expectedIntervals: input.expectedIntervals, unavailable: input.unavailable, details: input.details)
    }

    mutating func remove(keys: Set<SeriesKey>) { keys.forEach { baselines.removeValue(forKey: $0) } }
    mutating func pruneExternal(now: Date, maxAge: TimeInterval, maxCount: Int, removedSeries: Set<SeriesKey>) {
        for key in removedSeries where key.metric.source != "local" { baselines.removeValue(forKey: key) }
        for (key, var b) in baselines where key.metric.source != "local" {
            if now < b.seenAt {
                b.seenAt = now
                baselines[key] = b
            } else if now.timeIntervalSince(b.seenAt) > maxAge { baselines.removeValue(forKey: key) }
        }
        let external = baselines.filter { $0.key.metric.source != "local" }
        guard external.count > maxCount else { return }
        external.sorted { $0.value.seenAt != $1.value.seenAt ? $0.value.seenAt < $1.value.seenAt : SeriesKey.canonicalOrder($0.key, $1.key) }
            .prefix(external.count - maxCount).forEach { baselines.removeValue(forKey: $0.key) }
    }
    mutating func removeAll() { baselines.removeAll() }
}
