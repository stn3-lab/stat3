import Foundation

/// One time series: a metric plus the point attributes that distinguish it from its siblings.
public struct SeriesKey: Hashable, Sendable, Codable {
    public let metric: MetricIdentity, attributes: MetricAttributes

    public init(metric: MetricIdentity, attributes: MetricAttributes = [:]) {
        (self.metric, self.attributes) = (metric, attributes)
    }
}

/// A sample value. Distributions are modelled so OTLP histograms are recognised honestly.
public enum SampleValue: Hashable, Sendable, Codable {
    case scalar(Double)
    case distribution(count: UInt64, sum: Double)

    public var isFinite: Bool { switch self { case .scalar(let value), .distribution(_, let value): value.isFinite } }
}

public struct Sample: Hashable, Sendable, Codable {
    public let series: SeriesKey, timestamp: Date, value: SampleValue

    public init(series: SeriesKey, timestamp: Date, value: SampleValue) throws {
        guard series.metric.isValid else { throw SampleError.invalidSeries }
        guard timestamp.timeIntervalSinceReferenceDate.isFinite else { throw SampleError.nonFiniteTimestamp }
        guard value.isFinite else { throw SampleError.nonFiniteValue }
        (self.series, self.timestamp, self.value) = (series, timestamp, value)
    }

    private enum CodingKeys: String, CodingKey { case series, timestamp, value }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(series: c.decode(SeriesKey.self, forKey: .series), timestamp: c.decode(Date.self, forKey: .timestamp), value: c.decode(SampleValue.self, forKey: .value))
        } catch let error as SampleError {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: error.description))
        }
    }
}

public enum SampleError: Error, Equatable, Sendable, CustomStringConvertible {
    case invalidSeries, nonFiniteTimestamp, nonFiniteValue

    public var description: String {
        switch self {
        case .invalidSeries: "a sample needs a valid series identity"
        case .nonFiniteTimestamp: "a sample timestamp must be finite"
        case .nonFiniteValue: "a sample value must be finite"
        }
    }
}

/// Whether the newest reading may be shown as current.
public enum Freshness: Hashable, Sendable, Codable {
    case fresh(receivedAt: Date)
    /// Real and drawable, but without a known cadence so age cannot be judged as fresh or stale.
    case aged(lastSeen: Date)
    case stale(lastSeen: Date, reason: StaleReason)
    case unavailable(reason: UnavailableReason)

    /// A series is stale after `max(3 × interval, 5 s)` without a sample; unknown cadence stays `.aged`.
    public static func evaluate(lastSeen: Date?, cadence: Cadence, now: Date = Date()) -> Freshness {
        guard let lastSeen else { return .unavailable(reason: .noData) }
        if now.timeIntervalSince(lastSeen) < -1 { return .stale(lastSeen: lastSeen, reason: .clockChanged) }
        guard let deadline = staleAfter(lastSeen: lastSeen, cadence: cadence) else { return .aged(lastSeen: lastSeen) }
        return now <= deadline ? .fresh(receivedAt: lastSeen) : .stale(lastSeen: lastSeen, reason: .intervalMissed)
    }

    /// The instant this reading stops being fresh (`max(3 × interval, 5 s)`), or `nil` if cadence is unknown.
    public static func staleAfter(lastSeen: Date, cadence: Cadence) -> Date? {
        guard let interval = cadence.interval else { return nil }
        let deadline = lastSeen.addingTimeInterval(max(3 * max(interval, 1), 5))
        return deadline.timeIntervalSinceReferenceDate.isFinite ? deadline : nil
    }

    public var isFresh: Bool { if case .fresh = self { true } else { false } }

    /// Whether the newest reading may be drawn (`fresh` or `aged`).
    public var isAvailable: Bool { switch self { case .fresh, .aged: true case .stale, .unavailable: false } }
}

public enum StaleReason: String, CaseIterable, Codable, Sendable { case sourceStopped, intervalMissed, clockChanged }

public enum UnavailableReason: Hashable, Sendable, Codable {
    case noData, unsupported, permissionDenied, notMonitored
    case sourceError(String)
}

/// How often a series reports: declared by a poller, inferred from sample spacing, or unknown.
public enum Cadence: Hashable, Sendable, Codable {
    case declared(TimeInterval), observed(TimeInterval), unknown

    public var interval: TimeInterval? {
        switch self { case .declared(let interval), .observed(let interval): interval.isFinite && interval > 0 ? interval : nil case .unknown: nil }
    }

    public static func resolve(declared: TimeInterval?, spacings: @autoclosure () -> [TimeInterval]) -> Cadence {
        if let declared, declared.isFinite, declared > 0 { return .declared(declared) }
        if let observed = observed(spacings: spacings()) { return .observed(observed) }
        return .unknown
    }

    public static func spacings(_ timestamps: [Date]) -> [TimeInterval] {
        guard timestamps.count >= 2 else { return [] }
        return (1..<timestamps.count).map { timestamps[$0].timeIntervalSince(timestamps[$0 - 1]) }
    }

    /// Lower quartile of positive spacings so sleep gaps do not inflate the inferred interval.
    public static func observed(spacings: [TimeInterval]) -> TimeInterval? {
        let positive = spacings.filter { $0.isFinite && $0 > 0 }.sorted()
        return positive.isEmpty ? nil : positive[positive.count / 4]
    }
}

// MARK: - Volume & Disk Readings

/// One volume's live throughput, read from the physical drive that backs it.
public struct VolumeActivity: Hashable, Sendable, Equatable {
    public let readBytesPerSecond: Double, writeBytesPerSecond: Double

    public init(readBytesPerSecond: Double, writeBytesPerSecond: Double) {
        (self.readBytesPerSecond, self.writeBytesPerSecond) = (readBytesPerSecond, writeBytesPerSecond)
    }

    public var isReading: Bool { readBytesPerSecond > 0 }
    public var isWriting: Bool { writeBytesPerSecond > 0 }
}

/// Cumulative bytes read and written since boot, summed over every physical drive (`IOBlockStorageDriver`).
public struct DiskByteTotals: Hashable, Sendable, Equatable {
    public let read: UInt64, write: UInt64
    public init(read: UInt64, write: UInt64) { (self.read, self.write) = (read, write) }
}

/// Mount class derived from mount flags (`MNT_LOCAL` / `MNT_REMOVABLE`), ordered local → network → removable.
public enum VolumeClass: String, CaseIterable, Codable, Sendable, PrefixedTitleKey {
    case local, network, removable

    public static let titleKeyPrefix = "panel.volumes"
    public var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }

    /// A mount order clamped to the class order; unclassified mounts default to `.local`.
    public static func grouped(_ mounts: [String], classes: [String: VolumeClass]) -> [String] {
        let buckets = Dictionary(grouping: mounts) { classes[$0] ?? .local }
        return Self.allCases.flatMap { buckets[$0] ?? [] }
    }
}

/// One volume's capacity split into used, purgeable, and free slices that always sum to the whole.
public struct VolumeUsage: Hashable, Sendable, Equatable {
    public enum Segment: String, CaseIterable, Sendable { case used, purgeable, free }

    public struct Piece: Hashable, Sendable {
        public let segment: Segment, fraction: Double, bytes: UInt64?
        public init(segment: Segment, fraction: Double, bytes: UInt64?) {
            (self.segment, self.fraction, self.bytes) = (segment, fraction, bytes)
        }
    }

    public let totalBytes: UInt64, usedBytes: UInt64, purgeableBytes: UInt64?, availableBytes: UInt64

    public init?(totalBytes: UInt64, purgeableBytes: UInt64?, availableBytes: UInt64) {
        guard totalBytes > 0 else { return nil }
        let available = min(availableBytes, totalBytes), used = totalBytes - available
        (self.totalBytes, self.availableBytes, self.usedBytes, self.purgeableBytes) =
            (totalBytes, available, used, purgeableBytes.map { min($0, used) })
    }

    /// Slices in display order: used, (optional) purgeable, free. Hiding purgeable folds its bytes into `used`.
    public func pieces(showingPurgeable: Bool) -> [Piece] {
        let total = Double(totalBytes)
        func piece(_ segment: Segment, _ bytes: UInt64?) -> Piece {
            Piece(segment: segment, fraction: bytes.map { Double($0) / total } ?? 0, bytes: bytes)
        }
        guard showingPurgeable else { return [piece(.used, usedBytes), piece(.free, availableBytes)] }
        let reclaimable = purgeableBytes ?? 0
        return [piece(.used, usedBytes - reclaimable), piece(.purgeable, purgeableBytes), piece(.free, availableBytes)]
    }
}

// MARK: - Network Address & Radio Readings

/// Address classification for `Edit IP Addresses` switches (`IN6_IFF_*` flags; unreadable stays `otherIPv6`).
public enum NetworkAddressKind: String, Sendable, Hashable, Codable, CaseIterable {
    case ipv4, securedIPv6, temporaryIPv6, dynamicIPv6, otherIPv6
}

public struct NetworkAddress: Hashable, Sendable, Codable {
    public let text: String, kind: NetworkAddressKind
    public init(text: String, kind: NetworkAddressKind) { (self.text, self.kind) = (text, kind) }
}

/// One interface's IPv4 configuration from SystemConfiguration's dynamic store.
public struct NetworkIPv4: Hashable, Sendable {
    public let addresses: [String], subnetMask: String?, router: String?, dns: [String]
    public var primaryAddress: String? { addresses.first }

    public init(addresses: [String] = [], subnetMask: String? = nil, router: String? = nil, dns: [String] = []) {
        (self.addresses, self.subnetMask, self.router, self.dns) = (addresses, subnetMask, router, dns)
    }
}

/// One interface's IPv6 configuration (router and DNS; addresses come from `getifaddrs`).
public struct NetworkIPv6: Hashable, Sendable {
    public let addresses: [String], router: String?, dns: [String]
    public var primaryAddress: String? { addresses.first }

    public init(addresses: [String] = [], router: String? = nil, dns: [String] = []) {
        (self.addresses, self.router, self.dns) = (addresses, router, dns)
    }
}

/// Live Wi-Fi radio parameters read via CoreWLAN. SSID is omitted to avoid location permission.
public struct NetworkWiFi: Hashable, Sendable {
    public let phyMode: String, band: String?, transmitRateMbps: Double?, rssi: Int?, noise: Int?, channel: String?
    public var snr: Int? { rssi.flatMap { r in noise.map { r - $0 } } }

    public init(
        phyMode: String, band: String? = nil, transmitRateMbps: Double? = nil,
        rssi: Int? = nil, noise: Int? = nil, channel: String? = nil
    ) {
        (self.phyMode, self.band, self.transmitRateMbps, self.rssi, self.noise, self.channel) =
            (phyMode, band, transmitRateMbps, rssi, noise, channel)
    }
}

/// Address visibility switches: four local classes plus the two public families.
public struct NetworkAddressFilter: Hashable, Sendable, Codable, DefaultCodableValue {
    @DefaultTrue public var privateIPv4: Bool
    @DefaultTrue public var securedIPv6: Bool
    @DefaultFalse public var temporaryIPv6: Bool
    @DefaultFalse public var dynamicIPv6: Bool
    @DefaultTrue public var publicIPv4: Bool
    @DefaultTrue public var publicIPv6: Bool

    public static let defaultValue = NetworkAddressFilter(
        privateIPv4: true, securedIPv6: true, temporaryIPv6: false, dynamicIPv6: false
    )
    public static let `default` = defaultValue

    public init(
        privateIPv4: Bool, securedIPv6: Bool, temporaryIPv6: Bool, dynamicIPv6: Bool,
        publicIPv4: Bool = true, publicIPv6: Bool = true
    ) {
        (self.privateIPv4, self.securedIPv6, self.temporaryIPv6, self.dynamicIPv6, self.publicIPv4, self.publicIPv6) =
            (privateIPv4, securedIPv6, temporaryIPv6, dynamicIPv6, publicIPv4, publicIPv6)
    }

    public func shows(_ kind: NetworkAddressKind) -> Bool {
        switch kind {
        case .ipv4: privateIPv4
        case .securedIPv6: securedIPv6
        case .temporaryIPv6: temporaryIPv6
        case .dynamicIPv6: dynamicIPv6
        case .otherIPv6: securedIPv6 || temporaryIPv6 || dynamicIPv6
        }
    }
}

/// Public addresses reported by the opt-in lookup. Unreachable families remain `nil`.
public struct PublicIPAddresses: Hashable, Sendable {
    public let ipv4: String?, ipv6: String?, failure: PublicIPFailure?
    public var isEmpty: Bool { ipv4 == nil && ipv6 == nil }

    public init(ipv4: String? = nil, ipv6: String? = nil, failure: PublicIPFailure? = nil) {
        (self.ipv4, self.ipv6, self.failure) = (ipv4, ipv6, failure)
    }
}

public enum PublicIPFailure: String, Hashable, Sendable { case unreachable }

// MARK: - Process Readings

/// One process reading for a second-level `Processes` row (unprivileged `proc_pid_rusage`).
public struct ProcessSample: Hashable, Sendable, Identifiable {
    public let pid: Int32, name: String
    /// Fraction of one core (may exceed 1) and physical footprint (`ri_phys_footprint`).
    public let cpuFraction: Double, memoryBytes: UInt64
    /// `nil` until a second sample exists: a rate without a baseline is unknown, not zero.
    public let diskReadBytesPerSecond: Double?, diskWrittenBytesPerSecond: Double?

    public init(
        pid: Int32, name: String, cpuFraction: Double, memoryBytes: UInt64,
        diskReadBytesPerSecond: Double? = nil, diskWrittenBytesPerSecond: Double? = nil
    ) {
        (self.pid, self.name, self.cpuFraction, self.memoryBytes, self.diskReadBytesPerSecond, self.diskWrittenBytesPerSecond) =
            (pid, name, cpuFraction, memoryBytes, diskReadBytesPerSecond, diskWrittenBytesPerSecond)
    }

    public var id: Int32 { pid }

    public var diskBytesPerSecond: Double? {
        guard diskReadBytesPerSecond != nil || diskWrittenBytesPerSecond != nil else { return nil }
        return (diskReadBytesPerSecond ?? 0) + (diskWrittenBytesPerSecond ?? 0)
    }

    public enum DiskProcessSort: String, CaseIterable, Codable, Sendable, PrefixedTitleKey {
        case automatic, read, write
        public static let titleKeyPrefix = "disk.sort"
    }

    public enum Sort: String, CaseIterable, Codable, Sendable { case cpu, memory, disk }

    private static func topRanked<K: Comparable>(_ samples: [ProcessSample], count: Int, by key: (ProcessSample) -> K?) -> [ProcessSample] {
        guard count > 0 else { return [] }
        return samples.compactMap { sample in key(sample).map { (sample, $0) } }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.pid < $1.0.pid }
            .prefix(count)
            .map(\.0)
    }

    public static func topDisk(_ samples: [ProcessSample], order: DiskProcessSort, count: Int) -> [ProcessSample] {
        topRanked(samples, count: count) { sample in
            switch order {
            case .automatic:
                if let r = sample.diskReadBytesPerSecond, let w = sample.diskWrittenBytesPerSecond { max(r, w) }
                else { sample.diskReadBytesPerSecond ?? sample.diskWrittenBytesPerSecond }
            case .read: sample.diskReadBytesPerSecond
            case .write: sample.diskWrittenBytesPerSecond
            }
        }
    }

    public static func top(_ samples: [ProcessSample], by sort: Sort, count: Int) -> [ProcessSample] {
        switch sort {
        case .cpu: topRanked(samples, count: count, by: \.cpuFraction)
        case .memory: topRanked(samples, count: count, by: \.memoryBytes)
        case .disk: topRanked(samples, count: count, by: \.diskBytesPerSecond)
        }
    }

    /// Merges same-name processes into one row. Disk rates are summed only when every member has one.
    public static func combined(_ samples: [ProcessSample]) -> [ProcessSample] {
        var groups: [String: [ProcessSample]] = [:], anonymous: [ProcessSample] = []
        for sample in samples {
            if sample.name.isEmpty || sample.name.hasPrefix("pid ") { anonymous.append(sample) }
            else { groups[sample.name, default: []].append(sample) }
        }
        func sumAll(_ values: [Double?]) -> Double? {
            values.contains(nil) ? nil : values.compactMap { $0 }.reduce(0, +)
        }
        let merged = groups.map { name, members -> ProcessSample in
            let rep = members.min { $0.cpuFraction != $1.cpuFraction ? $0.cpuFraction > $1.cpuFraction : $0.pid < $1.pid } ?? members[0]
            return ProcessSample(
                pid: rep.pid, name: name,
                cpuFraction: members.reduce(0) { $0 + $1.cpuFraction },
                memoryBytes: members.reduce(UInt64(0)) { total, member in
                    let (sum, overflow) = total.addingReportingOverflow(member.memoryBytes)
                    return overflow ? .max : sum
                },
                diskReadBytesPerSecond: sumAll(members.map(\.diskReadBytesPerSecond)),
                diskWrittenBytesPerSecond: sumAll(members.map(\.diskWrittenBytesPerSecond))
            )
        }
        return merged.sorted { $0.name < $1.name } + anonymous
    }
}
