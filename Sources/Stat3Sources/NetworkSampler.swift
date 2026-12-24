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

    private static let maxRetainedRoutingBytes = 262_144

    private var baseline = RateCounter<Totals>()
    private var routingBuffer: [UInt8] = []
    private let uptime: () -> TimeInterval, readTotals: (() -> Totals?)?

    public convenience init() { self.init(uptime: { ProcessInfo.processInfo.systemUptime }) }

    init(
        uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        readTotals: (() -> Totals?)? = nil
    ) {
        (self.uptime, self.readTotals) = (uptime, readTotals)
    }

    public func resetBaselines() { baseline.reset() }
    public func sample(now _: Date = Date()) -> NetworkSnapshot? { sample(uptime: uptime(), readTotals: readTotals ?? readSystemTotals) }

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

    private func readSystemTotals() -> Totals? {
        defer {
            if routingBuffer.count > Self.maxRetainedRoutingBytes {
                routingBuffer.removeAll(keepingCapacity: false)
            }
        }
        var mib = (CTL_NET, PF_ROUTE, Int32(0), Int32(0), NET_RT_IFLIST2, Int32(0))
        return withUnsafeMutablePointer(to: &mib) { ptr in
            ptr.withMemoryRebound(to: Int32.self, capacity: 6) { mibPtr in
                var length = routingBuffer.count
                if length > 0 {
                    let status = routingBuffer.withUnsafeMutableBytes { sysctl(mibPtr, 6, $0.baseAddress, &length, nil, 0) }
                    if status == 0 { return length > 0 ? parseRoutingBuffer(length: length) : nil }
                    guard errno == ENOMEM else { return nil }
                }
                length = 0
                guard sysctl(mibPtr, 6, nil, &length, nil, 0) == 0, length > 0 else { return nil }
                if routingBuffer.count < length {
                    routingBuffer = [UInt8](repeating: 0, count: max(length + length / 4, 4_096))
                }
                var filled = routingBuffer.count
                guard routingBuffer.withUnsafeMutableBytes({ sysctl(mibPtr, 6, $0.baseAddress, &filled, nil, 0) }) == 0,
                      filled > 0 else { return nil }
                return parseRoutingBuffer(length: filled)
            }
        }
    }

    private func parseRoutingBuffer(length: Int) -> Totals? {
        routingBuffer.withUnsafeBytes { raw in
            Self.parseRoutingTotals(from: UnsafeRawBufferPointer(rebasing: raw.prefix(length)), interfaceName: Self.interfaceName(forIndex:))
        }
    }

    static func parseRoutingTotals(from raw: UnsafeRawBufferPointer, interfaceName: (UInt32) -> String?) -> Totals? {
        let headerSize = MemoryLayout<if_msghdr2>.size, dlMinSize = MemoryLayout<sockaddr_dl>.size
        let dlDataOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data)
        var received: UInt64 = 0, sent: UInt64 = 0, perInterface: [String: Counters] = [:], found = false, offset = 0
        while offset + MemoryLayout<if_msghdr>.size <= raw.count {
            let header = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
            let messageLength = Int(header.ifm_msglen)
            guard messageLength > 0, offset + messageLength <= raw.count else { break }
            if header.ifm_type == UInt8(RTM_IFINFO2), messageLength >= headerSize {
                let info = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                let matchedName: String?
                if (info.ifm_addrs & RTA_IFP) != 0, let dlDataOffset,
                   let inline = inlinePhysicalInterfaceName(in: raw, at: offset + headerSize, limit: offset + messageLength,
                                                            dlMinSize: dlMinSize, dataOffset: dlDataOffset) {
                    matchedName = inline
                } else if let name = interfaceName(UInt32(info.ifm_index)), name.hasPrefix("en") || name.hasPrefix("pdp_ip") {
                    matchedName = name
                } else {
                    matchedName = nil
                }
                if let name = matchedName {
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

    /// Reads the interface name directly from `RTM_IFINFO2`'s trailing `sockaddr_dl` when present.
    /// Returns `.some(name)` for physical interfaces (`en*`, `pdp_ip*`), `.some("")` when a valid
    /// `sockaddr_dl` names a non-physical interface (avoiding fallback `if_indextoname`), or `nil`
    /// when no usable `sockaddr_dl` is attached.
    private static func inlinePhysicalInterfaceName(
        in raw: UnsafeRawBufferPointer, at dlOffset: Int, limit: Int, dlMinSize: Int, dataOffset: Int
    ) -> String?? {
        guard dlOffset + dlMinSize <= limit else { return nil }
        let dl = raw.loadUnaligned(fromByteOffset: dlOffset, as: sockaddr_dl.self)
        let nlen = Int(dl.sdl_nlen)
        guard Int32(dl.sdl_family) == AF_LINK, nlen > 0,
              dlOffset + dataOffset + nlen <= min(limit, dlOffset + Int(dl.sdl_len)) else { return nil }
        let nameSlice = raw[(dlOffset + dataOffset)..<(dlOffset + dataOffset + nlen)]
        guard isPhysicalInterfaceBytes(nameSlice) else { return .some(nil) }
        return .some(String(decoding: nameSlice, as: UTF8.self))
    }

    private static func isPhysicalInterfaceBytes(_ bytes: Slice<UnsafeRawBufferPointer>) -> Bool {
        let count = bytes.count, base = bytes.startIndex
        if count >= 2 && bytes[base] == 0x65 && bytes[base + 1] == 0x6E { return true } // "en"
        return count >= 6 && bytes[base] == 0x70 && bytes[base + 1] == 0x64 && bytes[base + 2] == 0x70
            && bytes[base + 3] == 0x5F && bytes[base + 4] == 0x69 && bytes[base + 5] == 0x70 // "pdp_ip"
    }

    private static func interfaceName(forIndex index: UInt32) -> String? {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(IF_NAMESIZE)) { buffer in
            guard let base = buffer.baseAddress else { return nil }
            base[0] = 0
            guard if_indextoname(index, base) != nil else { return nil }
            return String(decoding: UnsafeRawBufferPointer(buffer).prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
