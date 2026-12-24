import CoreWLAN
import Darwin
import XCTest
import Stat3Model
@testable import Stat3Sources

final class NetworkSamplerTests: XCTestCase {
    private func totals(_ perInterface: [String: (UInt64, UInt64)]) -> NetworkSampler.Totals {
        let map = perInterface.mapValues { NetworkSampler.Counters(received: $0.0, sent: $0.1) }
        return (map.values.reduce(0) { $0 + $1.received }, map.values.reduce(0) { $0 + $1.sent }, map)
    }

    private func assertSnapshotRates(
        _ snapshot: NetworkSnapshot, received: Double, sent: Double, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(snapshot.receivedBytesPerSecond, received, accuracy: 1e-6, file: file, line: line)
        XCTAssertEqual(snapshot.sentBytesPerSecond, sent, accuracy: 1e-6, file: file, line: line)
    }

    func testPerInterfaceRatesDivideEachInterfaceByTheSameInterval() {
        let rates = NetworkSampler.perInterfaceRates(
            current: ["en0": .init(received: 3_000, sent: 1_000), "en1": .init(received: 500, sent: 100)],
            previous: ["en0": .init(received: 1_000, sent: 400), "en1": .init(received: 100, sent: 0)],
            interval: 2
        )
        XCTAssertEqual(rates["en0"], NetworkInterfaceRate(receivedBytesPerSecond: 1_000, sentBytesPerSecond: 300))
        XCTAssertEqual(rates["en1"], NetworkInterfaceRate(receivedBytesPerSecond: 200, sentBytesPerSecond: 50))
    }

    func testAnInterfaceWithNoBaselineGetsNoRate() {
        let rates = NetworkSampler.perInterfaceRates(current: ["en5": .init(received: 9_000, sent: 9_000)], previous: [:], interval: 1)
        XCTAssertTrue(rates.isEmpty, "a first sighting is not a measurement")
    }

    func testACounterThatWentBackwardsIsNotARate() {
        let rates = NetworkSampler.perInterfaceRates(
            current: ["en0": .init(received: 10, sent: 10), "en1": .init(received: 500, sent: 900)],
            previous: ["en0": .init(received: 1_000, sent: 1_000), "en1": .init(received: 100, sent: 500)],
            interval: 1
        )
        XCTAssertNil(rates["en0"], "a reset counter produces a negative delta, not a rate")
        XCTAssertEqual(rates["en1"], NetworkInterfaceRate(receivedBytesPerSecond: 400, sentBytesPerSecond: 400))
    }

    func testIPv6FlagsBecomeTheAddressClassesTheSheetFilters() {
        let cases: [(UInt32, NetworkAddressKind)] = [
            (0x0400, .securedIPv6), (0x0080, .temporaryIPv6), (0x0100, .dynamicIPv6),
            (0, .otherIPv6), (0x0480, .securedIPv6),
        ]
        for (flags, expected) in cases {
            XCTAssertEqual(NetworkDetailsSampler.kind(ipv6Flags: flags), expected)
        }
    }

    /// Lists every physical / tunnel interface, even one with neither an address
    /// nor a SystemConfiguration service — its "Not Connected" card prints those by BSD name.
    func testTheInterfaceRuleKeepsAddresslessPhysicalInterfaces() {
        for name in ["en2", "en0", "utun7", "pdp_ip0", "ipsec0", "ppp0"] { XCTAssertTrue(NetworkDetailsSampler.lists(name: name)) }
        for name in ["awdl0", "lo0"] { XCTAssertFalse(NetworkDetailsSampler.lists(name: name)) }
    }

    func testInterfaceClassificationHandlesLocalizedWiFiBuiltInVPNAndNonVPNUtun() {
        let addr = [NetworkAddress(text: "192.168.1.5", kind: .ipv4)]
        let metadata = NetworkDetailsSampler.CachedMetadata(
            names: ["en0": "WLAN", "en1": "Wi-Fi Dock", "utun4": "WireGuard"],
            services: [:], wifiInterfaces: ["en0"], vpnTunnels: ["utun4"], location: nil
        )
        for (name, display, isWiFi, isVPN) in [
            ("en0", "WLAN", true, false), ("en1", "Wi-Fi Dock", false, false),
            ("utun0", "utun0", false, false), ("utun4", "WireGuard", false, true),
            ("ipsec0", "ipsec0", false, true), ("ppp0", "ppp0", false, true),
        ] {
            let info = NetworkDetailsSampler.interfaceInfo(name: name, addresses: addr, isUp: true, metadata: metadata)
            XCTAssertEqual(info.displayName, display, name)
            XCTAssertEqual(info.isWiFi, isWiFi, name)
            XCTAssertEqual(info.isVPN, isVPN, name)
        }
    }

    func testServiceUUIDsUnionIPv4AndIPv6KeysWithoutDuplicates() {
        let uuids = NetworkDetailsSampler.serviceUUIDs(
            v4Keys: ["State:/Network/Service/SVC-V4-ONLY/IPv4", "State:/Network/Service/SVC-DUAL/IPv4"],
            v6Keys: ["State:/Network/Service/SVC-DUAL/IPv6", "State:/Network/Service/SVC-V6-ONLY/IPv6"]
        )
        XCTAssertEqual(uuids, ["SVC-V4-ONLY", "SVC-DUAL", "SVC-V6-ONLY"])
    }

    func testWiFiChannelWidthUsesStandardMHzCasing() {
        XCTAssertEqual(
            [.width20MHz, .width40MHz, .width80MHz, .width160MHz].map(NetworkDetailsSampler.widthText),
            ["20 MHz", "40 MHz", "80 MHz", "160 MHz"]
        )
    }

    func testWiFiPHYModeHandlesKnownCasesWiFi7RawValueAndUnknown() {
        let cases: [(CWPHYMode, String)] = [
            (.mode11a, "802.11a"), (.mode11b, "802.11b"), (.mode11g, "802.11g"),
            (.mode11n, "802.11n"), (.mode11ac, "802.11ac"), (.mode11ax, "802.11ax"), (.modeNone, "—"),
        ]
        for (mode, expected) in cases {
            XCTAssertEqual(NetworkDetailsSampler.phyModeText(mode), expected)
        }
        XCTAssertEqual(NetworkDetailsSampler.phyModeText(rawValue: 7), "802.11be")
        if let wifi7 = CWPHYMode(rawValue: 7) {
            XCTAssertEqual(NetworkDetailsSampler.phyModeText(wifi7), "802.11be")
        }
        XCTAssertEqual(NetworkDetailsSampler.phyModeText(rawValue: 99), "—")
    }

    private func cachedMetadata(
        names: [String: String] = [:], wifi: Set<String> = [], location: String?
    ) -> NetworkDetailsSampler.CachedMetadata {
        .init(names: names, services: [:], wifiInterfaces: wifi, location: location)
    }

    func testMetadataCacheInvalidatesImmediatelyWhenInterfaceNamesChange() {
        let sampler = NetworkDetailsSampler(), start = Date(timeIntervalSince1970: 1_000)
        var loads = 0
        func metadata(_ name: String) -> NetworkDetailsSampler.CachedMetadata {
            loads += 1
            return cachedMetadata(names: ["utun3": name], location: name)
        }
        let homeIP = [NetworkAddress(text: "192.168.1.5", kind: .ipv4)], officeIP = [NetworkAddress(text: "10.0.0.42", kind: .ipv4)]

        _ = sampler.refreshCacheIfNeeded(now: start, interfaceAddresses: ["en0": homeIP]) { metadata("initial") }
        _ = sampler.refreshCacheIfNeeded(now: start.addingTimeInterval(10), interfaceAddresses: ["en0": homeIP]) { metadata("unused") }
        XCTAssertEqual(loads, 1)

        // Address switch on en0 and rapid VPN tunnel addition both invalidate within 60s; 60s expiry refreshes normally.
        let switched = sampler.refreshCacheIfNeeded(now: start.addingTimeInterval(12), interfaceAddresses: ["en0": officeIP]) { metadata("Office") }
        XCTAssertEqual(loads, 2)
        XCTAssertEqual(switched.location, "Office")

        let vpnAdded = sampler.refreshCacheIfNeeded(now: start.addingTimeInterval(15), interfaceAddresses: ["en0": officeIP, "utun3": []]) { metadata("WireGuard") }
        XCTAssertEqual(loads, 3)
        XCTAssertEqual(vpnAdded.names["utun3"], "WireGuard")

        _ = sampler.refreshCacheIfNeeded(now: start.addingTimeInterval(76), interfaceAddresses: ["en0": officeIP, "utun3": []]) { metadata("refreshed") }
        XCTAssertEqual(loads, 4)
    }

    func testNetworkSamplerRatesUseMonotonicUptimeAcrossWallClockJumps() throws {
        var monotonic: TimeInterval = 200, counters = totals(["en0": (1_000, 500)])
        let sampler = NetworkSampler(uptime: { monotonic }, readTotals: { counters }), wall = Date(timeIntervalSince1970: 10_000)
        XCTAssertNil(sampler.sample(now: wall))

        // Wall clock jumps backward then forward by 1 hour while monotonic uptime advances 2s each time.
        for (wallOffset, rx, tx) in [(-3_600.0, UInt64(5_000), UInt64(1_500)), (3_600.0, 9_000, 2_500)] {
            monotonic += 2
            counters = totals(["en0": (rx, tx)])
            let snap = try XCTUnwrap(sampler.sample(now: wall.addingTimeInterval(wallOffset)))
            assertSnapshotRates(snap, received: 2_000, sent: 500)
            XCTAssertEqual(snap.interfaceRates["en0"]?.receivedBytesPerSecond, 2_000)
        }
    }

    func testMetadataCacheExpiresImmediatelyOnBackwardWallClockJump() {
        let sampler = NetworkDetailsSampler(), start = Date(timeIntervalSince1970: 5_000)
        var loads = 0
        func load(_ date: Date, _ location: String) -> NetworkDetailsSampler.CachedMetadata {
            sampler.refreshCacheIfNeeded(now: date, interfaceAddresses: ["en0": []]) {
                loads += 1
                return cachedMetadata(location: location)
            }
        }
        _ = load(start, "initial")
        XCTAssertEqual(loads, 1)
        let jumped = start.addingTimeInterval(-3_600)
        XCTAssertEqual(load(jumped, "reloaded").location, "reloaded")
        XCTAssertEqual(loads, 2)
        XCTAssertEqual(load(jumped.addingTimeInterval(10), "unused").location, "reloaded")
        XCTAssertEqual(loads, 2)
    }

    func testInvalidateCacheDuringOffLockLoadDoesNotStoreStaleMetadata() {
        let sampler = NetworkDetailsSampler(), start = Date(timeIntervalSince1970: 2_000)
        var loads = 0
        let first = sampler.refreshCacheIfNeeded(now: start, interfaceAddresses: ["en0": []]) {
            loads += 1
            // Calling invalidateCache() inside load() also proves the lock is not held across load().
            sampler.invalidateCache()
            return cachedMetadata(names: ["en0": "Stale"], location: "Old")
        }
        XCTAssertTrue(loads == 1 && first.location == "Old")
        for (offset, location, expectedLoads, expectedLocation) in [(5.0, "Home", 2, "Home"), (10.0, "Unused", 2, "Home")] {
            let result = sampler.refreshCacheIfNeeded(now: start.addingTimeInterval(offset), interfaceAddresses: ["en0": []]) {
                loads += 1
                return cachedMetadata(names: ["en0": "Wi-Fi"], wifi: ["en0"], location: location)
            }
            XCTAssertTrue(loads == expectedLoads && result.location == expectedLocation)
        }
    }

    func testAggregateRateSurvivesInterfaceHotPlugAndUnplug() throws {
        var monotonic: TimeInterval = 100, current = totals(["en0": (1_000, 500), "en5": (10_000, 5_000)])
        let sampler = NetworkSampler(uptime: { monotonic }, readTotals: { current })
        XCTAssertNil(sampler.sample())

        // Unplugging en5, hot-plugging en6, summing both, then switching exclusively to an unseen en9.
        let steps: [([String: (UInt64, UInt64)], Double, Double, [String])] = [
            (["en0": (3_000, 1_500)], 1_000, 500, ["en0"]),
            (["en0": (5_000, 2_500), "en6": (50_000, 20_000)], 1_000, 500, ["en0"]),
            (["en0": (7_000, 3_500), "en6": (52_000, 21_000)], 2_000, 1_000, ["en0", "en6"]),
        ]
        for (interfaces, expectedRx, expectedTx, expectedKeys) in steps {
            monotonic += 2
            current = totals(interfaces)
            let snap = try XCTUnwrap(sampler.sample())
            assertSnapshotRates(snap, received: expectedRx, sent: expectedTx)
            XCTAssertEqual(snap.interfaceRates.keys.sorted(), expectedKeys)
        }
        monotonic += 2
        current = totals(["en9": (1_000, 1_000)])
        XCTAssertNil(sampler.sample())
    }

    func testParseRoutingTotalsHandlesUnalignedIfMsghdr2Offsets() throws {
        // Place a dummy header with an odd length ahead of `if_msghdr2` so the second message starts
        // at an unaligned byte offset.
        var dummy = if_msghdr(), info = if_msghdr2(), buffer = [UInt8]()
        (dummy.ifm_msglen, dummy.ifm_type) = (UInt16(MemoryLayout<if_msghdr>.size + 1), UInt8(RTM_NEWADDR))
        (info.ifm_msglen, info.ifm_type, info.ifm_index) = (UInt16(MemoryLayout<if_msghdr2>.size), UInt8(RTM_IFINFO2), 4)
        (info.ifm_data.ifi_ibytes, info.ifm_data.ifi_obytes) = (12_345, 6_789)
        withUnsafeBytes(of: &dummy) { buffer.append(contentsOf: $0) }
        buffer.append(0)
        XCTAssertEqual(buffer.count % 2, 1, "if_msghdr2 must start on an unaligned offset")
        withUnsafeBytes(of: &info) { buffer.append(contentsOf: $0) }

        let totals = try XCTUnwrap(buffer.withUnsafeBytes { NetworkSampler.parseRoutingTotals(from: $0) { $0 == 4 ? "en0" : nil } })
        XCTAssertEqual([totals.received, totals.sent, totals.perInterface["en0"]?.received, totals.perInterface["en0"]?.sent], [12_345, 6_789, 12_345, 6_789])
    }

    func testParseRoutingTotalsUsesInlineSockaddrDLAndSkipsNonPhysicalInterfaces() throws {
        let dataOffset = try XCTUnwrap(MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data))
        let dlMinSize = MemoryLayout<sockaddr_dl>.size
        let hdrSize = MemoryLayout<if_msghdr2>.size

        func appendIFInfo2(to buffer: inout [UInt8], index: UInt16, name: String, rx: UInt64, tx: UInt64) {
            let nameBytes = Array(name.utf8)
            let dlSize = max(dlMinSize, dataOffset + nameBytes.count)
            let msgLen = hdrSize + dlSize
            var info = if_msghdr2()
            (info.ifm_msglen, info.ifm_type, info.ifm_index, info.ifm_addrs) = (UInt16(msgLen), UInt8(RTM_IFINFO2), index, RTA_IFP)
            (info.ifm_data.ifi_ibytes, info.ifm_data.ifi_obytes) = (rx, tx)
            withUnsafeBytes(of: &info) { buffer.append(contentsOf: $0) }
            var dlBytes = [UInt8](repeating: 0, count: dlSize), dl = sockaddr_dl()
            (dl.sdl_len, dl.sdl_family, dl.sdl_nlen) = (UInt8(dlSize), UInt8(AF_LINK), UInt8(nameBytes.count))
            withUnsafeBytes(of: &dl) { dlBytes.replaceSubrange(0..<min($0.count, dlSize), with: $0.prefix(dlSize)) }
            dlBytes.replaceSubrange(dataOffset..<(dataOffset + nameBytes.count), with: nameBytes)
            buffer.append(contentsOf: dlBytes)
        }

        var buffer: [UInt8] = []
        appendIFInfo2(to: &buffer, index: 1, name: "lo0", rx: 99_999, tx: 99_999)
        appendIFInfo2(to: &buffer, index: 2, name: "utun0", rx: 88_888, tx: 88_888)
        appendIFInfo2(to: &buffer, index: 3, name: "en0", rx: 4_000, tx: 1_500)
        appendIFInfo2(to: &buffer, index: 4, name: "pdp_ip0", rx: 500, tx: 250)

        var fallbackCalls = 0
        let totals = try XCTUnwrap(buffer.withUnsafeBytes {
            NetworkSampler.parseRoutingTotals(from: $0) { _ in
                fallbackCalls += 1
                return nil
            }
        })
        XCTAssertEqual(fallbackCalls, 0, "inline sockaddr_dl should avoid if_indextoname fallback")
        XCTAssertEqual(totals.received, 4_500)
        XCTAssertEqual(totals.sent, 1_750)
        XCTAssertEqual(Set(totals.perInterface.keys), ["en0", "pdp_ip0"])
    }

    func testMacAddressHandlesUnalignedSockaddrDLAndRejectsTruncatedBounds() throws {
        let dataOffset = try XCTUnwrap(MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data))
        let minSize = MemoryLayout<sockaddr_dl>.size

        func buildSockaddrDL(sdlLen: UInt8, name: String, alen: UInt8, mac: [UInt8], leadingPad: Int = 1) -> [UInt8] {
            let nameBytes = Array(name.utf8), payloadSize = max(minSize, dataOffset + nameBytes.count + mac.count)
            var bytes = [UInt8](repeating: 0, count: leadingPad + payloadSize), link = sockaddr_dl()
            (link.sdl_len, link.sdl_family, link.sdl_nlen, link.sdl_alen) = (sdlLen, UInt8(AF_LINK), UInt8(nameBytes.count), alen)
            withUnsafeBytes(of: &link) { bytes.replaceSubrange(leadingPad..<(leadingPad + min($0.count, payloadSize)), with: $0.prefix(payloadSize)) }
            bytes.replaceSubrange((leadingPad + dataOffset)..<(leadingPad + dataOffset + nameBytes.count), with: nameBytes)
            bytes.replaceSubrange((leadingPad + dataOffset + nameBytes.count)..<(leadingPad + dataOffset + nameBytes.count + mac.count), with: mac)
            return bytes
        }

        func parseUnaligned(_ bytes: [UInt8]) -> String? {
            bytes.withUnsafeBytes { NetworkDetailsSampler.macAddress(from: UnsafeRawBufferPointer(rebasing: $0.dropFirst())) }
        }
        // Valid sockaddr_dl starting at an unaligned +1 byte offset.
        XCTAssertEqual(
            parseUnaligned(buildSockaddrDL(sdlLen: UInt8(minSize), name: "en0", alen: 6, mac: [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])),
            "AA:BB:CC:DD:EE:FF"
        )
        // Truncated sdl_len: dataOffset (8) + nlen (10) + 6 = 24 > sdl_len (20) must return nil.
        XCTAssertNil(parseUnaligned(buildSockaddrDL(sdlLen: UInt8(minSize), name: "longifname", alen: 6, mac: [0x11, 0x22, 0x33, 0x44, 0x55, 0x66])))
        // Non-6-byte link address lengths and undersized buffers must return nil.
        for badAlen: UInt8 in [0, 4, 8] {
            XCTAssertNil(parseUnaligned(buildSockaddrDL(sdlLen: UInt8(minSize), name: "en0", alen: badAlen, mac: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06])))
        }
        let tiny = [UInt8](repeating: 0, count: minSize - 1)
        XCTAssertNil(tiny.withUnsafeBytes { NetworkDetailsSampler.macAddress(from: $0) })
    }
}
