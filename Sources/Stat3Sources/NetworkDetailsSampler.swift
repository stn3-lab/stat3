import CoreWLAN
import Darwin
import Foundation
import os
import Stat3Model
import SystemConfiguration

/// One network interface the panel lists: its BSD name, the user-visible service behind it, the
/// addresses it currently holds, and whether the link is up.
public struct NetworkInterfaceInfo: Hashable, Sendable {
    public let name: String, serviceName: String?, addresses: [NetworkAddress], isUp: Bool
    /// The link-layer address; `nil` for tunnels and interfaces that do not expose one.
    public let macAddress: String?
    /// IPv4 / IPv6 configuration from SystemConfiguration. `nil` when the service has none.
    public let ipv4: NetworkIPv4?, ipv6: NetworkIPv6?
    /// Radio parameters, only for a Wi-Fi interface with the radio on.
    public let wifi: NetworkWiFi?
    /// SystemConfiguration classification for Wi-Fi hardware and active VPN tunnels.
    public let isWiFi: Bool, isVPN: Bool

    public init(
        name: String, serviceName: String?, addresses: [NetworkAddress], isUp: Bool,
        macAddress: String? = nil, ipv4: NetworkIPv4? = nil, ipv6: NetworkIPv6? = nil, wifi: NetworkWiFi? = nil,
        isWiFi: Bool = false, isVPN: Bool = false
    ) {
        (self.name, self.serviceName, self.addresses, self.isUp, self.macAddress, self.ipv4, self.ipv6, self.wifi, self.isWiFi, self.isVPN) =
            (name, serviceName, addresses, isUp, macAddress, ipv4, ipv6, wifi, isWiFi, isVPN)
    }

    /// Service name when the system has one (`Wi-Fi`), else the BSD name (`en7`). Never a guess.
    public var displayName: String { serviceName ?? name }
}

/// The structured part of the network that is not a metric: interfaces with their addresses and
/// the current network location. Collected unprivileged (`getifaddrs`, SystemConfiguration,
/// `preferences.plist`); no subprocess, no outbound traffic.
public struct NetworkDetails: Hashable, Sendable {
    public let interfaces: [NetworkInterfaceInfo], location: String?
    public init(interfaces: [NetworkInterfaceInfo], location: String?) { (self.interfaces, self.location) = (interfaces, location) }

    /// Interfaces with at least one address (connected interfaces).
    public var connected: [NetworkInterfaceInfo] { interfaces.filter { !$0.addresses.isEmpty } }

    /// Interfaces with no address. The panel draws "Not connected" only when non-empty.
    public var inactive: [NetworkInterfaceInfo] { interfaces.filter { $0.addresses.isEmpty } }

    /// Every connected address, in interface order, for the `IP addresses` card.
    public var addresses: [NetworkAddress] { connected.flatMap(\.addresses) }
}

/// Reads interfaces and their addresses with `getifaddrs`, service names with SystemConfiguration
/// and the location from the system preferences plist. Service names and the location change
/// rarely, so they are cached for a minute; `getifaddrs` runs on every call.
public final class NetworkDetailsSampler: Sendable {
    private struct CacheState: Sendable {
        var metadata = CachedMetadata(names: [:], services: [:], wifiInterfaces: [], vpnTunnels: [], location: nil)
        var interfaceAddresses: [String: [NetworkAddress]]?
        var date: Date = .distantPast
        var generation: UInt64 = 0
        var lastIncludeWiFi: Bool?
    }

    private let cache = OSAllocatedUnfairLock(initialState: CacheState())
    private let cacheInterval: TimeInterval = 60
    private let readWiFi: @Sendable (String) -> NetworkWiFi?

    public convenience init() { self.init(readWiFi: Self.wifiDetails(for:)) }

    init(readWiFi: @escaping @Sendable (String) -> NetworkWiFi?) { self.readWiFi = readWiFi }

    var lastSampleIncludedWiFi: Bool? { cache.withLock(\.lastIncludeWiFi) }

    /// Clears cached SystemConfiguration metadata so the next sample reloads after sleep/wake.
    public func invalidateCache() {
        cache.withLock { state in state = CacheState(generation: state.generation &+ 1) }
    }

    public func sample(now: Date = Date(), includeWiFi: Bool = false) -> NetworkDetails {
        cache.withLock { $0.lastIncludeWiFi = includeWiFi }
        // Read active interface addresses first so VPN churn and Wi-Fi/DHCP/Location switches
        // invalidate the service/Wi-Fi metadata cache immediately instead of waiting 60s.
        let entries = Self.interfaces()
        let addressesByInterface = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.addresses) })
        let cached = refreshCacheIfNeeded(now: now, interfaceAddresses: addressesByInterface, load: Self.loadMetadata)
        let interfaces = entries.map { entry in
            Self.interfaceInfo(
                name: entry.name, addresses: entry.addresses, isUp: entry.isUp, mac: entry.mac,
                metadata: cached, wifi: (includeWiFi && cached.wifiInterfaces.contains(entry.name)) ? readWiFi(entry.name) : nil
            )
        }
        return NetworkDetails(interfaces: interfaces, location: cached.location)
    }

    static func interfaceInfo(
        name: String, addresses: [NetworkAddress], isUp: Bool, mac: String? = nil,
        metadata: CachedMetadata, wifi: NetworkWiFi? = nil
    ) -> NetworkInterfaceInfo {
        NetworkInterfaceInfo(
            name: name, serviceName: metadata.names[name], addresses: addresses, isUp: isUp, macAddress: mac,
            ipv4: metadata.services[name]?.ipv4, ipv6: metadata.services[name]?.ipv6, wifi: wifi,
            isWiFi: metadata.wifiInterfaces.contains(name),
            isVPN: metadata.vpnTunnels.contains(name) || name.hasPrefix("ipsec") || name.hasPrefix("ppp")
        )
    }

    struct CachedMetadata: Sendable {
        var names: [String: String], services: [String: ServiceNetwork]
        var wifiInterfaces: Set<String>, vpnTunnels: Set<String> = [], location: String?
    }

    func refreshCacheIfNeeded(
        now: Date, interfaceAddresses: [String: [NetworkAddress]], load: () -> CachedMetadata
    ) -> CachedMetadata {
        let lookup: (metadata: CachedMetadata?, generation: UInt64) = cache.withLock { state in
            let elapsed = now.timeIntervalSince(state.date)
            return (elapsed >= 0 && elapsed < cacheInterval && state.interfaceAddresses == interfaceAddresses ? state.metadata : nil, state.generation)
        }
        if let metadata = lookup.metadata { return metadata }

        let loaded = load()
        cache.withLock { state in
            guard state.generation == lookup.generation else { return }
            (state.metadata, state.interfaceAddresses, state.date) = (loaded, interfaceAddresses, now)
            state.generation &+= 1
        }
        return loaded
    }

    private struct Entry { var name: String, addresses: [NetworkAddress] = [], isUp = false, mac: String? = nil }

    /// IPv4 and IPv6 addresses for `en*` / `pdp_ip*` / `utun*` / `ipsec*` / `ppp*` interfaces,
    /// excluding loopback and link-local addresses. Nothing is invented when an interface has none.
    private static func interfaces() -> [Entry] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }
        // One socket answers `SIOCGIFAFLAG_IN6` for every address; without it v6 falls back to `otherIPv6`.
        let flagSocket = socket(AF_INET6, SOCK_DGRAM, 0)
        defer { if flagSocket >= 0 { close(flagSocket) } }

        var byName: [String: Entry] = [:], pointer: UnsafeMutablePointer<ifaddrs>? = head
        while let interface = pointer {
            defer { pointer = interface.pointee.ifa_next }
            guard let rawName = interface.pointee.ifa_name else { continue }
            let name = String(cString: rawName)
            guard Self.lists(name: name) else { continue }
            var entry = byName[name] ?? Entry(name: name)
            let flags = Int32(interface.pointee.ifa_flags)
            entry.isUp = entry.isUp || ((flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0)
            if let address = interface.pointee.ifa_addr {
                let family = Int32(address.pointee.sa_family)
                if family == AF_LINK, entry.mac == nil {
                    entry.mac = Self.macAddress(from: UnsafeRawBufferPointer(start: UnsafeRawPointer(address), count: Int(address.pointee.sa_len)))
                } else if family == AF_INET || family == AF_INET6 {
                    let text = host(of: address)
                    if !text.isEmpty, !Self.isLinkLocalAddress(text) {
                        entry.addresses.append(NetworkAddress(
                            text: text, kind: family == AF_INET ? .ipv4 : Self.ipv6Kind(of: address, interface: name, socket: flagSocket)
                        ))
                    }
                }
            }
            byName[name] = entry
        }
        return byName.values.sorted { $0.name < $1.name }.map { entry in
            var sorted = entry
            sorted.addresses.sort { ($0.kind == .ipv4) != ($1.kind == .ipv4) ? $0.kind == .ipv4 : $0.text < $1.text }
            return sorted
        }
    }

    /// Every `en*` / `pdp_ip*` / `utun*` / `ipsec*` / `ppp*` interface belongs in the panel, address or not.
    static func lists(name: String) -> Bool {
        name.hasPrefix("en") || name.hasPrefix("pdp_ip") || name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("ppp")
    }

    private static func isLinkLocalAddress(_ text: String) -> Bool {
        let utf8 = text.utf8
        if utf8.count >= 5 {
            var it = utf8.makeIterator()
            if let b0 = it.next(), let b1 = it.next(), let b2 = it.next(), let b3 = it.next(), let b4 = it.next(),
               (b0 | 0x20) == 0x66 && (b1 | 0x20) == 0x65 && b2 == 0x38 && b3 == 0x30 && b4 == 0x3A {
                return true // "fe80:"
            }
        }
        return text.hasPrefix("169.254.")
    }

    /// `SIOCGIFAFLAG_IN6` = `_IOWR('i', 73, struct in6_ifreq)` following Darwin's `_IOC` layout.
    private static let in6AddressFlagRequest: UInt = 0xC000_0000
        | ((UInt(MemoryLayout<in6_ifreq>.size) & 0x1fff) << 16)
        | (UInt(UInt8(ascii: "i")) << 8) | 73

    /// Kernel per-address IPv6 flags (`ifa_flags` only carries interface flags).
    private static func ipv6Kind(
        of address: UnsafeMutablePointer<sockaddr>, interface name: String, socket fd: Int32
    ) -> NetworkAddressKind {
        guard fd >= 0, Int(address.pointee.sa_len) >= MemoryLayout<sockaddr_in6>.size else {
            return .otherIPv6
        }
        var request = in6_ifreq()
        withUnsafeMutableBytes(of: &request.ifr_name) { raw in
            let chars = raw.bindMemory(to: CChar.self)
            guard let base = chars.baseAddress else { return }
            _ = name.withCString { strncpy(base, $0, Int(IFNAMSIZ) - 1) }
        }
        request.ifr_ifru.ifru_addr = UnsafeRawPointer(address).loadUnaligned(as: sockaddr_in6.self)
        guard ioctl(fd, in6AddressFlagRequest, &request) == 0 else { return .otherIPv6 }
        return kind(ipv6Flags: UInt32(bitPattern: request.ifr_ifru.ifru_flags6))
    }

    /// Pure mapping so flag precedence can be tested without an interface.
    static func kind(ipv6Flags: UInt32) -> NetworkAddressKind {
        if ipv6Flags & 0x0400 != 0 { return .securedIPv6 }   // IN6_IFF_SECURED
        if ipv6Flags & 0x0080 != 0 { return .temporaryIPv6 } // IN6_IFF_TEMPORARY
        if ipv6Flags & 0x0100 != 0 { return .dynamicIPv6 }   // IN6_IFF_DYNAMIC
        return .otherIPv6
    }

    private static func host(of address: UnsafeMutablePointer<sockaddr>) -> String {
        withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(NI_MAXHOST)) { host in
            guard let base = host.baseAddress else { return "" }
            base[0] = 0
            let status = getnameinfo(address, socklen_t(address.pointee.sa_len), base, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            return status == 0 ? String(decoding: UnsafeRawBufferPointer(host).prefix { $0 != 0 }, as: UTF8.self) : ""
        }
    }

    /// IPv4 / IPv6 configuration behind each BSD interface from the dynamic store, keyed by BSD name.
    struct ServiceNetwork: Equatable, Sendable { var ipv4: NetworkIPv4?, ipv6: NetworkIPv6? }

    static func serviceUUIDs(v4Keys: [String], v6Keys: [String]) -> [String] {
        var seen: Set<String> = []
        return (v4Keys + v6Keys).compactMap { key in
            let uuid = key.split(separator: "/").dropLast().last.map(String.init) ?? ""
            return (!uuid.isEmpty && seen.insert(uuid).inserted) ? uuid : nil
        }
    }

    static func serviceDetails(
        v4Keys: [String], v6Keys: [String], value: (String) -> [String: Any]?
    ) -> [String: ServiceNetwork] {
        var result: [String: ServiceNetwork] = [:]
        for uuid in serviceUUIDs(v4Keys: v4Keys, v6Keys: v6Keys) {
            let prefix = "State:/Network/Service/\(uuid)", v4 = value("\(prefix)/IPv4"), v6 = value("\(prefix)/IPv6")
            guard let device = (v4?["InterfaceName"] as? String) ?? (v6?["InterfaceName"] as? String), !device.isEmpty else { continue }
            let dns = value("\(prefix)/DNS")?["ServerAddresses"] as? [String] ?? []
            let newV4 = v4.map {
                NetworkIPv4(addresses: $0["Addresses"] as? [String] ?? [], subnetMask: ($0["SubnetMasks"] as? [String])?.first,
                            router: $0["Router"] as? String, dns: dns.filter { !$0.contains(":") })
            }
            let newV6 = v6.map {
                NetworkIPv6(addresses: $0["Addresses"] as? [String] ?? [], router: $0["Router"] as? String, dns: dns.filter { $0.contains(":") })
            }
            let existing = result[device]
            result[device] = ServiceNetwork(ipv4: newV4 ?? existing?.ipv4, ipv6: newV6 ?? existing?.ipv6)
        }
        return result
    }

    private static func loadMetadata() -> CachedMetadata {
        var names: [String: String] = [:], vpnServices: [String] = [], tunnels: [String] = [], serviceDetails: [String: ServiceNetwork] = [:]
        if let preferences = SCPreferencesCreate(nil, "Stat3" as CFString, nil),
           let services = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService] {
            for service in services {
                guard let interface = SCNetworkServiceGetInterface(service),
                      let name = SCNetworkServiceGetName(service) as String?, !name.isEmpty else { continue }
                if let bsdName = SCNetworkInterfaceGetBSDName(interface) as String? { names[bsdName] = name }
                if (SCNetworkInterfaceGetInterfaceType(interface) as String?) == "VPN" { vpnServices.append(name) }
            }
        }
        let wifiInterfaces = Set(((SCNetworkInterfaceCopyAll() as? [SCNetworkInterface]) ?? []).compactMap { interface -> String? in
            guard let type = SCNetworkInterfaceGetInterfaceType(interface), CFEqual(type, kSCNetworkInterfaceTypeIEEE80211),
                  let bsdName = SCNetworkInterfaceGetBSDName(interface) as String?, !bsdName.isEmpty else { return nil }
            return bsdName
        })
        if let store = SCDynamicStoreCreate(nil, "Stat3.network" as CFString, nil, nil) {
            func keys(_ pattern: String) -> [String] { SCDynamicStoreCopyKeyList(store, pattern as CFString) as? [String] ?? [] }
            func dict(_ key: String) -> [String: Any]? { SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any] }

            tunnels = keys("State:/Network/Service/.*/VPN").compactMap { key in
                let base = (key as NSString).deletingLastPathComponent
                return ["IPv4", "IPv6", "DNS"].lazy.compactMap {
                    (dict("\(base)/\($0)")?["InterfaceName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                }.first
            }
            let unnamed = tunnels.filter { names[$0] == nil }
            if unnamed.count == 1, vpnServices.count == 1 { names[unnamed[0]] = vpnServices[0] }
            serviceDetails = Self.serviceDetails(v4Keys: keys("State:/Network/Service/.*/IPv4"), v6Keys: keys("State:/Network/Service/.*/IPv6"), value: dict)
        }
        return CachedMetadata(names: names, services: serviceDetails, wifiInterfaces: wifiInterfaces, vpnTunnels: Set(tunnels), location: readLocation())
    }

    /// `sockaddr_dl` carries the interface name followed by the six MAC bytes.
    static func macAddress(from raw: UnsafeRawBufferPointer) -> String? {
        guard let base = raw.baseAddress, raw.count >= MemoryLayout<sockaddr_dl>.size,
              let dataOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) else { return nil }
        let link = base.loadUnaligned(as: sockaddr_dl.self), macOffset = dataOffset + Int(link.sdl_nlen)
        guard Int(link.sdl_alen) == 6, macOffset + 6 <= min(Int(link.sdl_len), raw.count) else { return nil }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 17) { out in
            func hex(_ nibble: UInt8) -> UInt8 { nibble < 10 ? 0x30 + nibble : 0x37 + nibble }
            for index in 0..<6 {
                let byte = raw.load(fromByteOffset: macOffset + index, as: UInt8.self)
                let pos = index * 3
                out[pos] = hex(byte >> 4)
                out[pos + 1] = hex(byte & 0x0F)
                if index < 5 { out[pos + 2] = 0x3A }
            }
            return String(decoding: out, as: UTF8.self)
        }
    }

    /// CoreWLAN live radio parameters. SSID is never read (requires location permission).
    static func wifiDetails(for deviceName: String) -> NetworkWiFi? {
        guard let interface = CWWiFiClient.shared().interface(withName: deviceName), interface.powerOn() else { return nil }
        let channel = interface.wlanChannel(), rate = interface.transmitRate(), rssi = interface.rssiValue(), noise = interface.noiseMeasurement()
        let band: String? = channel.flatMap {
            switch $0.channelBand {
            case .band2GHz: "2GHz"
            case .band5GHz: "5GHz"
            case .band6GHz: "6GHz"
            default: nil
            }
        }
        return NetworkWiFi(
            phyMode: phyModeText(interface.activePHYMode()), band: band,
            transmitRateMbps: rate > 0 ? rate : nil, rssi: rssi != 0 ? rssi : nil, noise: noise != 0 ? noise : nil,
            channel: channel.map { "\($0.channelNumber)" + (widthText($0.channelWidth).map { " (\($0))" } ?? "") }
        )
    }

    static func phyModeText(_ mode: CWPHYMode) -> String { phyModeText(rawValue: mode.rawValue) }

    static func phyModeText(rawValue: Int) -> String {
        switch rawValue {
        case CWPHYMode.mode11a.rawValue: "802.11a"
        case CWPHYMode.mode11b.rawValue: "802.11b"
        case CWPHYMode.mode11g.rawValue: "802.11g"
        case CWPHYMode.mode11n.rawValue: "802.11n"
        case CWPHYMode.mode11ac.rawValue: "802.11ac"
        case CWPHYMode.mode11ax.rawValue: "802.11ax"
        case 7: "802.11be" // Wi-Fi 7 (`CWPHYMode.mode11be` is absent from the macOS 15 SDK)
        default: "—"
        }
    }

    static func widthText(_ width: CWChannelWidth) -> String? {
        switch width {
        case .width20MHz: "20 MHz"
        case .width40MHz: "40 MHz"
        case .width80MHz: "80 MHz"
        case .width160MHz: "160 MHz"
        default: nil
        }
    }

    /// Current location's user-facing name from `CurrentSet` → `Sets[<id>].UserDefinedName`.
    static func readLocation(at path: String = "/Library/Preferences/SystemConfiguration/preferences.plist") -> String? {
        guard let data = FileManager.default.contents(atPath: path),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let currentSet = plist["CurrentSet"] as? String,
              let sets = plist["Sets"] as? [String: Any] else { return nil }
        let key = currentSet.split(separator: "/").last.map(String.init) ?? currentSet
        return (sets[key] as? [String: Any])?["UserDefinedName"] as? String
    }
}
