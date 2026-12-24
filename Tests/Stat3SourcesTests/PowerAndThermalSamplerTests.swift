import CoreFoundation
import Foundation
import IOKit
import XCTest
import Stat3Model
@testable import Stat3Sources

final class PowerAndThermalSamplerTests: XCTestCase {
    private typealias Key = PowerSampler.ChannelKey
    private typealias SMCValue = (type: String, bytes: [UInt8])

    // MARK: - PowerSampler

    private func assertSnapshot(
        _ snapshot: PowerSnapshot, cpu: Double?, gpu: Double?, ane: Double?, ram: Double?, total: Double?,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        for (actual, expected) in [
            (snapshot.cpuWatts, cpu), (snapshot.gpuWatts, gpu),
            (snapshot.aneWatts, ane), (snapshot.ramWatts, ram), (snapshot.totalWatts, total),
        ] {
            if let expected {
                XCTAssertEqual(try XCTUnwrap(actual, file: file, line: line), expected, accuracy: 1e-6, file: file, line: line)
            } else {
                XCTAssertNil(actual, file: file, line: line)
            }
        }
    }

    private func assertPower(
        group: String, _ samples: [(String, Double, Double)], interval: TimeInterval,
        cpu: Double?, gpu: Double?, ane: Double?, ram: Double?, total: Double?,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let previous = Dictionary(uniqueKeysWithValues: samples.map { (Key(group: group, name: $0.0), $0.1) })
        let current = Dictionary(uniqueKeysWithValues: samples.map { (Key(group: group, name: $0.0), $0.2) })
        let snapshot = try XCTUnwrap(PowerSampler.computeSnapshot(previous: previous, current: current, interval: interval), file: file, line: line)
        try assertSnapshot(snapshot, cpu: cpu, gpu: gpu, ane: ane, ram: ram, total: total, file: file, line: line)
    }

    func testPartialPowerSnapshotKeepsAvailableDomainsWhenOneResets() throws {
        // ANE counter resets (decreases), other domains advance cleanly over 1 second.
        try assertPower(group: "Energy Model", [
            ("PACC0_CPU0", 10_000, 15_000), ("GPU Energy", 5_000, 8_000), ("ANE", 2_000, 500), ("DRAM0", 1_000, 2_000),
        ], interval: 1.0, cpu: 5.0, gpu: 3.0, ane: nil, ram: 1.0, total: 9.0)
    }

    func testPartialPowerSnapshotAllowsMissingDomains() throws {
        try assertPower(group: "CLPC", [
            ("CPU Energy", 1_000, 3_000), ("GPU Energy", 2_000, 6_000),
        ], interval: 2.0, cpu: 1.0, gpu: 2.0, ane: nil, ram: nil, total: 3.0)
    }

    func testPowerSnapshotReturnsNilWhenAllCountersAreUnchangedOrReset() {
        let cpu = Key(group: "Energy Model", name: "PACC0_CPU0")
        for current in [1_000.0, 500.0] {
            XCTAssertNil(PowerSampler.computeSnapshot(previous: [cpu: 1_000], current: [cpu: current], interval: 1.0))
        }
    }

    func testPowerSamplerUsesMonotonicUptimeAcrossWallClockJumps() throws {
        let cpu = Key(group: "CLPC", name: "CPU Energy")
        var monotonic: TimeInterval = 300, counters: [Key: Double] = [cpu: 1_000]
        let sampler = PowerSampler(uptime: { monotonic }, readCounters: { counters }), wall = Date(timeIntervalSince1970: 10_000)
        XCTAssertNil(sampler.sample(at: wall))

        // Wall clock steps backward then forward by 1 hour while monotonic uptime advances 2s each time.
        for (wallOffset, nextEnergy, expectedWatts) in [(-3_600.0, 5_000.0, 2.0), (3_600.0, 11_000.0, 3.0)] {
            monotonic += 2
            counters = [cpu: nextEnergy]
            let snap = try XCTUnwrap(sampler.sample(at: wall.addingTimeInterval(wallOffset)))
            XCTAssertEqual(try XCTUnwrap(snap.cpuWatts), expectedWatts, accuracy: 1e-6)
        }
    }

    func testUltraMultiDiePowerChannelsStripDiePrefixAndSumAcrossDies() throws {
        try assertPower(group: "Energy Model", [
            ("DIE_0_EACC_CPU0", 1_000, 3_000), ("DIE_1_PACC0_CPU0", 2_000, 6_000),
            ("DIE_0_GPU Energy", 500, 2_500), ("DIE_1_GPU Energy", 500, 4_500),
            ("DIE_0_ANE", 100, 600), ("DIE_1_ANE", 200, 1_200),
            ("DIE_0_DRAM0", 300, 1_300), ("DIE_1_DRAM0", 400, 2_400),
        ], interval: 2.0, cpu: 3.0, gpu: 3.0, ane: 0.75, ram: 1.5, total: 8.25)
    }

    // MARK: - ThermalSampler

    private static func flt(_ value: Float) -> SMCValue { ("flt", withUnsafeBytes(of: value.bitPattern.littleEndian, Array.init)) }
    private static func ui8(_ value: UInt8) -> SMCValue { ("ui8", [value]) }
    private func readCount(_ key: String, in smc: FakeSMC) -> Int { smc.readKeys.filter { $0 == key }.count }
    private func makeThermal(_ values: [String: SMCValue] = [:], keys: [String] = [], model: String = "Mac16,11") -> (FakeSMC, ThermalSampler) {
        let smc = FakeSMC(values: values, keys: keys)
        return (smc, ThermalSampler(smc: smc, model: model))
    }

    func testFanlessMacDoesNotProbeFanKeysAndSkipsAllKeysWithKnownModel() throws {
        let (smc, sampler) = makeThermal(["Tp01": Self.flt(45.0), "FNum": Self.ui8(0)])
        let snapshot = try XCTUnwrap(sampler.sample())
        XCTAssertEqual(smc.allKeysCallCount, 0, "known model table must not call allKeys()")
        XCTAssertTrue(snapshot.fans.isEmpty)
        XCTAssertFalse(
            smc.readKeys.contains { ["F0", "F1", "F2", "F3"].contains(String($0.prefix(2))) },
            "fanless Mac must not probe F0..F3 keys, got: \(smc.readKeys)"
        )
    }

    func testMultiFanReadsPerFanMaxRPMAndLazyAllKeysForUnknownModel() throws {
        let (smc, sampler) = makeThermal([
            "Tp01": Self.flt(52.0), "Tg05": Self.flt(48.0), "FNum": Self.ui8(2),
            "F0Ac": Self.flt(1_500), "F0Mx": Self.flt(5_000), "F1Ac": Self.flt(2_100), "F1Mx": Self.flt(6_000),
        ], keys: ["Tp01", "Tg05", "FNum"], model: "Mac99,9")
        XCTAssertEqual(smc.allKeysCallCount, 0, "allKeys() should be deferred until sample()")

        let expectedFans = [FanReading(index: 0, rpm: 1_500, maxRPM: 5_000), FanReading(index: 1, rpm: 2_100, maxRPM: 6_000)]
        let first = try XCTUnwrap(sampler.sample())
        XCTAssertEqual(smc.allKeysCallCount, 1)
        XCTAssertEqual(first.fans, expectedFans)
        XCTAssertFalse(smc.readKeys.contains("F2Ac"), "probing must stop strictly at FNum")

        let second = try XCTUnwrap(sampler.sample())
        XCTAssertEqual(smc.allKeysCallCount, 1, "allKeys() should be cached after first sample")
        XCTAssertEqual(second.fans, expectedFans)
        for key in ["F0Mx", "F1Mx"] {
            XCTAssertEqual(readCount(key, in: smc), 1, "static \(key) max RPM should be cached after the first read")
        }
    }

    func testFanlessMacMarksFanMetricsUnsupportedAndAllNilSensorsMarkTemperatureUnavailable() throws {
        let (_, thermal) = makeThermal(["FNum": Self.ui8(0)])
        let snapshot = try XCTUnwrap(thermal.sample())
        XCTAssertEqual(snapshot.fanCount, 0)
        XCTAssertTrue(snapshot.sensors.allSatisfy { $0.celsius == nil })

        let resource: ResourceID = "host-fanless"
        let batch = SystemSampler(resource: resource, interval: 1, thermalSampler: thermal).sample(includeSlow: true)
        for (metric, reason) in [
            (BuiltinMetrics.fanSpeed, UnavailableReason.unsupported),
            (BuiltinMetrics.fanUtilization, .unsupported), (BuiltinMetrics.temperature, .noData),
        ] {
            XCTAssertEqual(batch.unavailable[try metric.descriptor(source: "local", resource: resource).identity], reason)
        }
        // Total SMC failure on a known-model machine (every named sensor nil and FNum unreadable) must return nil.
        XCTAssertNil(makeThermal().1.sample())
    }

    func testThermalSamplerClampsExtremeFNum() throws {
        let (smc, thermal) = makeThermal(["Tp01": Self.flt(45.0), "FNum": Self.ui8(255)])
        let snapshot = try XCTUnwrap(thermal.sample())
        XCTAssertEqual(snapshot.fanCount, ThermalSampler.maxFanCount)
        let probedFanKeys = smc.readKeys.filter { $0.hasPrefix("F") && $0 != "FNum" }
        XCTAssertEqual(probedFanKeys.count, ThermalSampler.maxFanCount)
        XCTAssertTrue(probedFanKeys.allSatisfy { $0.count == 4 }, "SMC fan keys must be 4-char hex keys, got: \(probedFanKeys)")
        XCTAssertTrue(probedFanKeys.contains("FAAc") && probedFanKeys.contains("FFAc"))
        XCTAssertFalse(smc.readKeys.contains("F10Ac") || smc.readKeys.contains("F\(ThermalSampler.maxFanCount)Ac"))
    }

    func testThermalSamplerFormatsDoubleDigitFanIndicesAsHexKeys() throws {
        let (smc, sampler) = makeThermal([
            "Tp01": Self.flt(45.0), "FNum": Self.ui8(16),
            "F0Ac": Self.flt(1_200), "F0Mx": Self.flt(4_800), "F9Ac": Self.flt(1_900), "F9Mx": Self.flt(5_200),
            "FAAc": Self.flt(2_100), "FAMx": Self.flt(5_500), "FFAc": Self.flt(2_600), "FFMx": Self.flt(6_000),
        ])
        let expected = [
            FanReading(index: 0, rpm: 1_200, maxRPM: 4_800), FanReading(index: 9, rpm: 1_900, maxRPM: 5_200),
            FanReading(index: 10, rpm: 2_100, maxRPM: 5_500), FanReading(index: 15, rpm: 2_600, maxRPM: 6_000),
        ]
        XCTAssertEqual(try XCTUnwrap(sampler.sample()).fans, expected)
        for invalid in ["F10Ac", "F10Mx", "F15Ac", "F15Mx"] {
            XCTAssertFalse(smc.readKeys.contains(invalid), "must not query 5-char SMC key \(invalid)")
        }
        XCTAssertEqual(try XCTUnwrap(sampler.sample()).fans, expected)
        for key in ["FAMx", "FFMx"] {
            XCTAssertEqual(readCount(key, in: smc), 1, "static hex fan max RPM \(key) should be cached")
        }
    }

    func testThermalSamplerGuardsNonFiniteAndOverflowingFloatFNum() throws {
        for (raw, expected) in [
            (Double.nan, nil), (.infinity, nil), (-.infinity, nil), (1e30, ThermalSampler.maxFanCount), (-1e30, 0),
        ] as [(Double, Int?)] { XCTAssertEqual(ThermalSampler.clampedFanCount(raw), expected) }

        for extreme in [Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude, .nan, .infinity, -.infinity] {
            let snapshot = try XCTUnwrap(makeThermal(["Tp01": Self.flt(45.0), "FNum": Self.flt(extreme)]).1.sample())
            XCTAssertEqual(snapshot.fanCount, extreme.isFinite ? (extreme > 0 ? ThermalSampler.maxFanCount : 0) : nil)
        }
    }

    func testSMCResponseValidationRejectsNonZeroResultAndWrongSize() {
        for (status, result, size, expected) in [
            (KERN_SUCCESS, UInt8(0), SMCReader.structSize, true), (KERN_SUCCESS, 132, SMCReader.structSize, false),
            (KERN_SUCCESS, 0, SMCReader.structSize - 4, false), (KERN_FAILURE, 0, SMCReader.structSize, false),
        ] { XCTAssertEqual(SMCReader.isValidResponse(status: status, result: result, outputSize: size), expected) }
    }

    func testSMCDecodeHandlesSupportedTypesAndShortBuffers() {
        for (bytes, type, expected) in [
            (Self.flt(42.5).bytes, "flt ", 42.5), ([0x2D, 0x80], "sp78", 45.5), ([0xFF, 0x80], "sp78", -0.5),
            ([0x17, 0x70], "fpe2", 1_500.0), ([0x0A], "ui8 ", 10.0), ([0x01, 0x02], "ui16", 258.0),
            ([0x00, 0x01, 0x00, 0x02], "ui32", 65_538.0), ([0xFE], "si8 ", -2.0), ([0xFF, 0xFE], "si16", -2.0),
            ([0x01], "ui16", nil), ([0x01, 0x02, 0x03], "ui32", nil), ([0x01, 0x02], "flt", nil), ([0x01], "xxxx", nil),
        ] as [([UInt8], String, Double?)] { XCTAssertEqual(SMCReader.decode(bytes, type: type), expected) }
    }

    func testThermalSamplerRejectsNegativeFanRPMAndRetriesTransientNilMaxRPM() throws {
        let (smc, sampler) = makeThermal(["Tp01": Self.flt(50.0), "FNum": Self.ui8(2), "F0Ac": Self.flt(-100), "F1Ac": Self.flt(1_800)])
        // Tick 1: negative F0Ac rejected; F1Mx transient nil (not cached). Tick 2: F1Mx recovered and cached. Tick 3: cached.
        for (maxToSet, expectedMax, expectedReads) in [(nil as Float?, nil as Double?, 1), (5_500, 5_500, 2), (nil, 5_500, 2)] {
            if let maxToSet { smc.values["F1Mx"] = Self.flt(maxToSet) }
            let snap = try XCTUnwrap(sampler.sample())
            XCTAssertEqual(snap.fans, [FanReading(index: 1, rpm: 1_800, maxRPM: expectedMax)])
            XCTAssertEqual(readCount("F1Mx", in: smc), expectedReads)
        }
    }

    func testTransientFanZeroFailurePreservesFanOneIndexAndOmitsPrimarySeries() throws {
        let (smc, thermal) = makeThermal(["Tp01": Self.flt(50.0), "FNum": Self.ui8(2), "F1Ac": Self.flt(2_400), "F1Mx": Self.flt(6_000)])
        XCTAssertEqual(try XCTUnwrap(thermal.sample()).fans, [FanReading(index: 1, rpm: 2_400, maxRPM: 6_000)])

        let system = SystemSampler(resource: "host-fans", interval: 1, thermalSampler: thermal)
        let degraded = system.sample(includeSlow: true)
        for (metric, expected) in [(BuiltinMetrics.fanSpeed, 2_400.0), (BuiltinMetrics.fanUtilization, 0.4)] {
            let matches = degraded.samples.filter { $0.series.metric.name == metric.name }
            XCTAssertEqual(matches.count, 1, "Fan 1 must not be duplicated onto the unqualified primary series")
            XCTAssertEqual(matches[0].series.attributes["fan"], "1")
            XCTAssertEqual(matches[0].value, .scalar(expected))
        }

        // When Fan 0 recovers, both real indices and the unqualified Fan 0 primary series emit accurately.
        smc.values["F0Ac"] = Self.flt(1_500)
        smc.values["F0Mx"] = Self.flt(5_000)
        let recoveredSpeeds = system.sample(includeSlow: true).samples.filter { $0.series.metric.name == BuiltinMetrics.fanSpeed.name }
        XCTAssertEqual(Set(recoveredSpeeds.compactMap { $0.series.attributes["fan"] }), ["0", "1"])
        XCTAssertEqual(recoveredSpeeds.first { $0.series.attributes.isEmpty }?.value, .scalar(1_500))
    }

    func testThermalSamplerDoesNotCacheTransientEmptyAllKeys() throws {
        let (smc, sampler) = makeThermal(model: "Mac99,9")
        // Tick 1: transient empty key list must not stick in cachedTemperatureKeys.
        XCTAssertNil(sampler.sample())
        XCTAssertEqual(smc.allKeysCallCount, 1)

        // Tick 2: SMC keys recover and are now cached; Tick 3: non-empty cache avoids re-enumerating allKeys().
        smc.keys = ["Tp01"]
        smc.values["Tp01"] = Self.flt(51.0)
        for _ in 0..<2 {
            let snap = try XCTUnwrap(sampler.sample())
            XCTAssertEqual(smc.allKeysCallCount, 2)
            XCTAssertEqual(try XCTUnwrap(snap.cpuCelsius), 51.0, accuracy: 1e-6)
        }
    }

    func testIOReportForEachChannelGuardsCFTypeIDs() {
        var visited = 0, seenNames: [String] = []
        XCTAssertFalse(IOReportLibrary.forEachChannel(in: ["IOReportChannels": "not-an-array"] as CFDictionary) { _ in visited += 1 })
        XCTAssertEqual(visited, 0)

        let mixed = ["IOReportChannels": ["not-a-dict", ["name": "valid"], 42] as [Any]] as CFDictionary
        XCTAssertTrue(IOReportLibrary.forEachChannel(in: mixed) { dict in
            if let name = (dict as NSDictionary)["name"] as? String { seenNames.append(name) }
        })
        XCTAssertEqual(seenNames, ["valid"])
    }
}

private final class FakeSMC: SMCReading {
    var values: [String: (type: String, bytes: [UInt8])]
    var keys: [String]
    private(set) var readKeys: [String] = []
    private(set) var allKeysCallCount = 0

    init(values: [String: (type: String, bytes: [UInt8])] = [:], keys: [String] = []) {
        (self.values, self.keys) = (values, keys)
    }

    func read(_ key: String) -> (type: String, bytes: [UInt8])? {
        readKeys.append(key)
        return values[key]
    }

    func allKeys() -> [String] {
        allKeysCallCount += 1
        return keys
    }
}
