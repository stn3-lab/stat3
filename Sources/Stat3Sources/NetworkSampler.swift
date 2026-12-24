import Darwin
import Foundation

public struct NetworkSnapshot: Equatable, Sendable {
    public let receivedBytesPerSecond: Double, sentBytesPerSecond: Double
    /// One rate pair per physical interface, keyed by BSD name. A tunnel interface has no entry:
    /// the collector does not count it, so neither may the separate bandwidth cards.
    public let interfaceRates: [String: NetworkInterfaceRate]

    public init(
        receivedBytesPerSecond: Double, sentBytesPerSecond: Double,
        interfaceRates: [String: NetworkInterfaceRate] = [:]
    ) {
        (self.receivedBytesPerSecond, self.sentBytesPerSecond, self.interfaceRates) =
            (receivedBytesPerSecond, sentBytesPerSecond, interfaceRates)
    }
}

public struct NetworkInterfaceRate: Equatable, Sendable {
    public let receivedBytesPerSecond: Double, sentBytesPerSecond: Double

    public init(receivedBytesPerSecond: Double, sentBytesPerSecond: Double) {
        (self.receivedBytesPerSecond, self.sentBytesPerSecond) = (receivedBytesPerSecond, sentBytesPerSecond)
    }
}

/// Physical-interface throughput from `NET_RT_IFLIST2` counters. VPN tunnels are excluded because
/// they carry a second copy of the same bytes. The first call establishes a baseline and returns nil.
public final class NetworkSampler {
    struct Counters { var received: UInt64, sent: UInt64 }
    typealias Totals = (received: UInt64, sent: UInt64, perInterface: [String: Counters])

    private var baseline = RateCounter<Totals>()
    private let uptime: () -> TimeInterval, readTotals: () -> Totals?

    public convenience init() { self.init(uptime: { ProcessInfo.processInfo.systemUptime }) }

    init(
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        readTotals: @escaping () -> Totals? = NetworkSampler.readSystemTotals
    ) {
        (self.uptime, self.readTotals) = (uptime, readTotals)
    }

    public func resetBaselines() { baseline.reset() }
    public func sample(now _: Date = Date()) -> NetworkSnapshot? { sample(uptime: uptime(), readTotals: readTotals) }

    func sample(uptime now: TimeInterval, readTotals: () -> Totals?) -> NetworkSnapshot? {
        guard let totals = readTotals(), let step = baseline.advance(to: totals, uptime: now) else { return nil }
        let interfaceRates = Self.perInterfaceRates(
            current: step.current.perInterface, previous: step.previous.perInterface, interval: step.interval
        )

        let receivedRate: Double, sentRate: Double
        if !step.current.perInterface.isEmpty || !step.previous.perInterface.isEmpty {
            guard !interfaceRates.isEmpty else { return nil }
            receivedRate = interfaceRates.values.reduce(0) { $0 + $1.receivedBytesPerSecond }
            sentRate = interfaceRates.values.reduce(0) { $0 + $1.sentBytesPerSecond }
        } else {
            guard let rates = RateCounter.pairRates(
                from: (step.previous.received, step.previous.sent),
                to: (step.current.received, step.current.sent),
                interval: step.interval
            ) else { return nil }
            (receivedRate, sentRate) = rates
        }
        return NetworkSnapshot(receivedBytesPerSecond: receivedRate, sentBytesPerSecond: sentRate, interfaceRates: interfaceRates)
    }

    /// A rate needs a baseline and a monotonic pair. An interface that appeared between the two
    /// samples gets no rate this tick rather than a made-up one; a counter that went backwards was
    /// reset by a replug, so its delta is not a rate.
    static func perInterfaceRates(
        current: [String: Counters], previous: [String: Counters], interval: TimeInterval
    ) -> [String: NetworkInterfaceRate] {
        var rates: [String: NetworkInterfaceRate] = [:]
        for (name, now) in current {
            guard let before = previous[name],
                  let pair = RateCounter.pairRates(from: (before.received, before.sent), to: (now.received, now.sent), interval: interval)
            else { continue }
            rates[name] = NetworkInterfaceRate(receivedBytesPerSecond: pair.0, sentBytesPerSecond: pair.1)
        }
        return rates
    }

    private static func readSystemTotals() -> Totals? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0], length = 0
        guard sysctl(&mib, 6, nil, &length, nil, 0) == 0, length > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        guard sysctl(&mib, 6, &buffer, &length, nil, 0) == 0, length > 0 else { return nil }
        return buffer.withUnsafeBytes { raw in
            parseRoutingTotals(from: UnsafeRawBufferPointer(rebasing: raw.prefix(length)), interfaceName: interfaceName(forIndex:))
        }
    }

    static func parseRoutingTotals(from raw: UnsafeRawBufferPointer, interfaceName: (UInt32) -> String?) -> Totals? {
        var received: UInt64 = 0, sent: UInt64 = 0, perInterface: [String: Counters] = [:], found = false, offset = 0
        while offset + MemoryLayout<if_msghdr>.size <= raw.count {
            let header = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
            let messageLength = Int(header.ifm_msglen)
            guard messageLength > 0, offset + messageLength <= raw.count else { break }
            if header.ifm_type == UInt8(RTM_IFINFO2), messageLength >= MemoryLayout<if_msghdr2>.size {
                let info = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                if let name = interfaceName(UInt32(info.ifm_index)), name.hasPrefix("en") || name.hasPrefix("pdp_ip") {
                    received &+= info.ifm_data.ifi_ibytes
                    sent &+= info.ifm_data.ifi_obytes
                    perInterface[name] = Counters(received: info.ifm_data.ifi_ibytes, sent: info.ifm_data.ifi_obytes)
                    found = true
                }
            }
            offset += messageLength
        }
        return found ? (received, sent, perInterface) : nil
    }

    private static func interfaceName(forIndex index: UInt32) -> String? {
        var nameChars = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard if_indextoname(index, &nameChars) != nil else { return nil }
        return String(cBuffer: nameChars)
    }
}
