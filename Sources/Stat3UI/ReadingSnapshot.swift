import Foundation
import Stat3Charts
import Stat3Model
import Stat3Sources

/// Everything a surface needs for one render pass. It is immutable so the UI can hand it between
/// tasks without sharing mutable caches.
public struct AppSnapshot: Hashable, Sendable {
    public var series: [ChartSeries], descriptors: [MetricIdentity: MetricDescriptor], unavailable: [MetricIdentity: UnavailableReason]
    public var hostResource: ResourceID?, storeError: String?, network: NetworkDetails?, sourceHealth: [SourceID: SourceHealth]
    public var otlpListener: OTLPListenerState?, declarations: [SourceDeclaration]
    public var volumeClasses: [String: VolumeClass], volumeActivity: [String: VolumeActivity], diskByteTotals: DiskByteTotals?
    public var machine: MachineIdentity?, publicIP: PublicIPAddresses?, bootTime: Date?, battery: BatteryStatus?
    public var generatedAt: Date, revision: UInt64

    public init(
        series: [ChartSeries] = [], descriptors: [MetricIdentity: MetricDescriptor] = [:],
        unavailable: [MetricIdentity: UnavailableReason] = [:], hostResource: ResourceID? = nil,
        storeError: String? = nil, network: NetworkDetails? = nil, sourceHealth: [SourceID: SourceHealth] = [:],
        otlpListener: OTLPListenerState? = nil, declarations: [SourceDeclaration] = [],
        volumeClasses: [String: VolumeClass] = [:], volumeActivity: [String: VolumeActivity] = [:],
        diskByteTotals: DiskByteTotals? = nil, machine: MachineIdentity? = nil,
        publicIP: PublicIPAddresses? = nil, bootTime: Date? = nil, battery: BatteryStatus? = nil,
        generatedAt: Date = Date(), revision: UInt64 = 0
    ) {
        (self.series, self.descriptors, self.unavailable, self.hostResource) = (series, descriptors, unavailable, hostResource)
        (self.storeError, self.network, self.sourceHealth, self.otlpListener) = (storeError, network, sourceHealth, otlpListener)
        (self.declarations, self.volumeClasses, self.volumeActivity, self.diskByteTotals) = (declarations, volumeClasses, volumeActivity, diskByteTotals)
        (self.machine, self.publicIP, self.bootTime, self.battery) = (machine, publicIP, bootTime, battery)
        (self.generatedAt, self.revision) = (generatedAt, revision)
    }

    public static let empty = AppSnapshot()
    public func reading(for refs: [MetricRef]) -> ChartReading { ChartReading(series: refs.flatMap { reading(for: $0).series }) }
    public func reading(for ref: MetricRef) -> ChartReading { ChartReading(series: Self.resolve(matchingSeries(for: ref), aggregation: ref.aggregation, now: generatedAt)) }
    public func matchingSeries(for ref: MetricRef) -> [ChartSeries] { Self.matching(series, for: ref, hostResource: hostResource, key: \.key) }

    static func matching<Element>(
        _ candidates: [Element], for ref: MetricRef, hostResource: ResourceID?, key: (Element) -> SeriesKey
    ) -> [Element] {
        let matching = candidates.filter { candidate in
            let k = key(candidate)
            guard k.metric.source == ref.source, k.metric.name == ref.name,
                  resourceMatches(ref.resource, resource: k.metric.resource, hostResource: hostResource) else { return false }
            guard let required = ref.attributes else { return true }
            return required.values.allSatisfy { k.attributes[$0.key] == $0.value }
        }
        // Prefer the plain series for unqualified refs when one exists alongside attributed series.
        guard ref.attributes == nil else { return matching }
        let plain = matching.filter { key($0).attributes.isEmpty }
        return plain.isEmpty ? matching : plain
    }

    static func resolve(_ matching: [ChartSeries], aggregation: Aggregation, now: Date) -> [ChartSeries] {
        switch aggregation {
        case .single: matching
        case .sum, .average, .maximum, .minimum: combine(matching, aggregation: aggregation, now: now).map { [$0] } ?? []
        }
    }

    /// The local fan indices the collector last reported, in SMC order.
    public var fanIndices: [Int] {
        Set(series.compactMap {
            $0.key.metric.source == "local" && $0.key.metric.name == BuiltinMetrics.fanSpeed.name ? $0.key.attributes["fan"].flatMap(Int.init) : nil
        }).sorted()
    }

    /// Appends ` · <host>` when multiple resources report the same external source + metric name.
    func disambiguatedTitle(_ base: String, for ref: MetricRef) -> String {
        guard ref.source != "local", case .id(let resource) = ref.resource, !base.hasSuffix(" · \(resource.rawValue)") else { return base }
        var resources: Set<ResourceID> = [resource]
        for id in series.map(\.key.metric) + Array(descriptors.keys) where id.source == ref.source && id.name == ref.name { resources.insert(id.resource) }
        return resources.count > 1 ? "\(base) · \(resource.rawValue)" : base
    }

    /// Why a reference has no reading, when the source said so — as opposed to a series that has not arrived yet.
    public func unavailableReason(for ref: MetricRef) -> UnavailableReason? {
        unavailable
            .filter { id, _ in id.source == ref.source && id.name == ref.name && Self.resourceMatches(ref.resource, resource: id.resource, hostResource: hostResource) }
            .min { $0.key.resource.rawValue < $1.key.resource.rawValue }?.value
    }

    private static func resourceMatches(_ selector: ResourceSelector, resource: ResourceID, hostResource: ResourceID?) -> Bool {
        switch selector { case .all: true case .thisHost: hostResource == resource case .id(let id): id == resource }
    }

    private static func combine(_ series: [ChartSeries], aggregation: Aggregation, now: Date) -> ChartSeries? {
        guard let first = series.first else { return nil }
        if series.count == 1 { return first }
        let available = series.filter(\.isAvailable), sources = available.isEmpty ? series : available
        var buckets: [Date: [Double]] = [:]
        for candidate in sources {
            for point in candidate.points where point.value.isFinite { buckets[point.timestamp, default: []].append(point.value) }
        }
        let points = buckets.compactMap { ts, vals in apply(aggregation, vals).map { ChartPoint(timestamp: ts, value: $0) } }.sorted { $0.timestamp < $1.timestamp }
        let interval = sources.compactMap(\.expectedInterval).min()
        let freshness: Freshness = if available.isEmpty {
            series.first { if case .stale = $0.freshness { true } else { false } }?.freshness
                ?? series.first { if case .unavailable = $0.freshness { true } else { false } }?.freshness ?? .unavailable(reason: .noData)
        } else if points.isEmpty {
            .unavailable(reason: .noData)
        } else {
            Freshness.evaluate(lastSeen: available.compactMap(\.latest?.timestamp).max(),
                               cadence: Cadence.resolve(declared: interval, spacings: Cadence.spacings(points.map(\.timestamp))), now: now)
        }
        return ChartSeries(key: first.key, display: first.display, points: points, latest: points.last, freshness: freshness, expectedInterval: interval)
    }

    private static func apply(_ aggregation: Aggregation, _ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        switch aggregation {
        case .single: return values.last
        case .sum:
            let total = values.reduce(0, +)
            if total.isFinite { return total }
            let scaled = values.reduce(0.0) { $0 + $1 / 2 } * 2
            return scaled.isFinite ? scaled : nil
        case .average:
            var mean = 0.0
            for (index, value) in values.enumerated() {
                let n = Double(index + 1), delta = value - mean
                mean += delta.isFinite ? delta / n : (value / n - mean / n)
            }
            return mean.isFinite ? mean : nil
        case .maximum: return values.max()
        case .minimum: return values.min()
        }
    }
}

/// Pure snapshot assembly and freshness helpers shared by the coordinator, controller, and panels.
enum SnapshotBuilder {
    static func series(
        from states: [SeriesKey: SeriesState], unavailable: [MetricIdentity: UnavailableReason],
        expectedIntervals: [SeriesKey: TimeInterval], displays: [MetricIdentity: MetricDisplay], at now: Date
    ) -> [ChartSeries] {
        states.map { key, state in
            let base = displays[key.metric] ?? DisplayDefaults.display(for: state.descriptor), points = state.points
            return ChartSeries(
                key: key, display: display(for: base, attributes: key.attributes), points: points, latest: points.last,
                freshness: freshness(key: key, points: points, unavailable: unavailable, expectedIntervals: expectedIntervals, now: now),
                expectedInterval: expectedIntervals[key]
            )
        }.sorted { SeriesKey.canonicalOrder($0.key, $1.key) }
    }

    static func freshness(
        key: SeriesKey, points: [ChartPoint], unavailable: [MetricIdentity: UnavailableReason],
        expectedIntervals: [SeriesKey: TimeInterval], now: Date
    ) -> Freshness {
        unavailable[key.metric].map { .unavailable(reason: $0) }
            ?? Freshness.evaluate(lastSeen: points.last?.timestamp, cadence: cadence(declared: expectedIntervals[key], points: points), now: now)
    }

    private static func cadence(declared: TimeInterval?, points: [ChartPoint]) -> Cadence { Cadence.resolve(declared: declared, spacings: Cadence.spacings(points.map(\.timestamp))) }
    static func nextStalenessDeadline(for snapshot: AppSnapshot) -> Date? { snapshot.series.compactMap(stalenessDeadline(for:)).min() }
    private static func stalenessDeadline(for series: ChartSeries) -> Date? {
        guard series.freshness.isFresh, let lastSeen = series.latest?.timestamp else { return nil }
        return Freshness.staleAfter(lastSeen: lastSeen, cadence: cadence(declared: series.expectedInterval, points: series.points))
    }

    static func needsRefresh(_ snapshot: AppSnapshot, at now: Date) -> Bool {
        snapshot.series.contains { series in
            if case .aged = series.freshness { return true }
            guard let lastSeen = series.latest?.timestamp else { return false }
            if now.timeIntervalSince(lastSeen) < -1 { return true }
            return stalenessDeadline(for: series).map { now > $0 } ?? false
        }
    }

    static func display(for base: MetricDisplay, attributes: MetricAttributes) -> MetricDisplay {
        guard !base.components.isEmpty, let c = base.components.first(where: { c in attributes.values.contains { $0.value == c.key } }) else { return base }
        return MetricDisplay(title: c.title, shortTitle: c.title, groupTitle: base.groupTitle, format: base.format, role: c.role, components: base.components)
    }
}

/// Display policy for non-builtin metrics: source owns the name; unit decides the format.
public enum DisplayDefaults {
    public static func display(for descriptor: MetricDescriptor) -> MetricDisplay {
        MetricDisplay(title: .literal(descriptor.identity.name.rawValue),
                      format: MetricFormat.defaultFor(unit: descriptor.unit, semantics: descriptor.semantics), role: .primary)
    }
}

@MainActor
public extension L10n {
    /// The line a surface writes under a reading that is not current. `fresh` has none.
    func text(for freshness: Freshness, now: Date = Date()) -> String? {
        switch freshness {
        case .fresh: nil
        case .aged(let lastSeen): ageText(since: lastSeen, now: now)
        case .stale(_, .sourceStopped): text("state.sourceStopped")
        case .stale(_, .intervalMissed): text("state.intervalMissed")
        case .stale(_, .clockChanged): text("state.clockChanged")
        case .unavailable(let reason): text(for: reason)
        }
    }

    private func ageText(since lastSeen: Date, now: Date) -> String {
        let delta = now.timeIntervalSince(lastSeen)
        guard delta.isFinite else { return MetricFormatter.missing }
        let seconds = Int(min(max(0, delta), 1e12).rounded())
        if seconds < 60 { return text("state.aged.seconds", count: seconds) }
        if seconds < 3_600 { return text("state.aged.minutes", count: seconds / 60) }
        if seconds < 86_400 { return text("state.aged.hours", count: seconds / 3_600) }
        return text("state.aged.days", count: seconds / 86_400)
    }

    func text(for reason: UnavailableReason) -> String {
        switch reason {
        case .noData: text("state.noData")
        case .unsupported: text("state.unsupported")
        case .permissionDenied: text("state.permissionDenied")
        case .notMonitored: text("state.notMonitored")
        case .sourceError: text("state.sourceError")
        }
    }
}
