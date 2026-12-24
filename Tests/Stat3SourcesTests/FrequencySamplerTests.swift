import Foundation
import XCTest
@testable import Stat3Sources

final class FrequencySamplerTests: XCTestCase {
    private typealias Channel = FrequencySampler.ChannelResidency
    private typealias Tables = FrequencySampler.DVFSTables

    /// Encodes raw `UInt32` frequencies as a `pmgr` `voltage-states*-sram` blob `(frequency, voltage)`.
    private static func makeSRAMBlob(_ rawFrequencies: [UInt32]) -> Data {
        var data = Data(capacity: rawFrequencies.count * 8)
        for (index, freq) in rawFrequencies.enumerated() {
            var f = freq.littleEndian
            var v = UInt32(700 + index * 20).littleEndian
            withUnsafeBytes(of: &f) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func parseTables(
        e: [UInt32]? = nil, p: [UInt32]? = nil, p1: [UInt32]? = nil, g: [UInt32]? = nil, extra: [String: [UInt32]] = [:]
    ) -> Tables {
        var props = extra.mapValues(Self.makeSRAMBlob)
        for (key, vals) in [("voltage-states1-sram", e), ("voltage-states5-sram", p), ("voltage-states13-sram", p1), ("voltage-states9-sram", g)] {
            if let vals { props[key] = Self.makeSRAMBlob(vals) }
        }
        return Tables.parse(pmgrProperties: props)
    }

    private func complex(_ name: String, _ states: [String], _ residencies: [Int64]) -> Channel { Channel(subgroup: "CPU Complex Performance States", name: name, stateNames: states, residencies: residencies) }
    private func voltage(_ name: String, _ states: [String], _ residencies: [Int64]) -> Channel { Channel(subgroup: "CPU Complex Voltage States", name: name, stateNames: states, residencies: residencies) }
    private func core(_ name: String, _ states: [String], _ residencies: [Int64]) -> Channel { Channel(subgroup: "CPU Core Performance States", name: name, stateNames: states, residencies: residencies) }
    private func gpu(_ name: String, _ states: [String], _ residencies: [Int64]) -> Channel { Channel(subgroup: "GPU Performance States", name: name, stateNames: states, residencies: residencies) }

    private func assertSnapshot(
        _ snap: FrequencySnapshot, e: Double?, p: Double?, cpu: Double?, gpu: Double?,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        for (actual, expected) in [(snap.eCoreMHz, e), (snap.pCoreMHz, p), (snap.cpuMHz, cpu), (snap.gpuMHz, gpu)] {
            if let expected {
                XCTAssertEqual(try XCTUnwrap(actual, file: file, line: line), expected, accuracy: 1e-6, file: file, line: line)
            } else {
                XCTAssertNil(actual, file: file, line: line)
            }
        }
    }

    private func assertFrequencies(
        in tables: Tables, _ cases: [(name: String, domain: FrequencySampler.Domain, count: Int, expected: [Double]?)],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        for c in cases {
            XCTAssertEqual(tables.frequencies(for: c.name, domain: c.domain, activeStateCount: c.count), c.expected, c.name, file: file, line: line)
        }
    }

    // MARK: - State-name filtering

    func testInactiveStateNameClassification() {
        for inactive in ["DOWN", "IDLE", "OFF", "idle", "Idle_Off", "SW_OFF", "NON_IDLE", "CLK_DOWN", ""] {
            XCTAssertTrue(FrequencySampler.isInactiveStateName(inactive), "Expected '\(inactive)' inactive")
        }
        for active in ["V0", "V18", "V0P6", "V18P0", "P0", "P1", "P15", "F3"] {
            XCTAssertFalse(FrequencySampler.isInactiveStateName(active), "Expected '\(active)' active")
        }
    }

    func testActiveResidenciesSkipsVariableIdleStateCountsAndPositions() {
        let cases: [([String]?, [Int64], [Int64]?)] = [
            (["V0", "V1", "V2"], [10, 20, 30], [10, 20, 30]),
            (["OFF", "P1", "P2", "P3"], [999, 10, 20, 30], [10, 20, 30]),
            (["DOWN", "IDLE", "IDLE_OFF", "V0P2", "V1P1", "V2P0", "OFF"], [100, 200, 300, 10, 20, 30, 400], [10, 20, 30]),
            (nil, [10, 20, 30], [10, 20, 30]),
            (["V0"], [10, 20], nil),
        ]
        for (names, residencies, expected) in cases {
            XCTAssertEqual(FrequencySampler.activeResidencies(stateNames: names, residencies: residencies), expected)
        }
        let sampleNames = ["DOWN", "IDLE", "V0P2", "IDLE_OFF", "V1P1", "OFF"]
        XCTAssertEqual(FrequencySampler.activeStateIndices(count: sampleNames.count) { sampleNames[Int($0)] }, [2, 4])
        XCTAssertEqual(FrequencySampler.activeStateIndices(count: 3, stateNameAt: nil), [0, 1, 2])
    }

    // MARK: - DVFS table parsing & domain matching

    func testDVFSCollidingStepCountsDoNotCollideAcrossDomains() throws {
        // ECPU and GPU both have 6 active steps; old `[Int: [Double]]` overwrote GPU with ECPU.
        let tables = parseTables(
            e: [600_000_000, 912_000_000, 1_284_000_000, 1_752_000_000, 2_004_000_000, 2_424_000_000],
            p: [660_000_000, 1_200_000_000, 1_800_000_000, 2_400_000_000, 3_000_000_000, 3_504_000_000],
            g: [0, 396_000_000, 528_000_000, 720_000_000, 924_000_000, 1_128_000_000, 1_398_000_000]
        )
        assertFrequencies(in: tables, [
            ("ECPU", .eCPU, 6, [600, 912, 1284, 1752, 2004, 2424]),
            ("PCPU", .pCPU, 6, [660, 1200, 1800, 2400, 3000, 3504]),
            ("GPUPH", .gpu, 6, [396, 528, 720, 924, 1128, 1398]),
        ])
    }

    func testDVFSClusterSpecificOverrideAndUnknownKeyFallback() throws {
        let tables = parseTables(
            e: [1_000_000, 2_000_000],
            p: [1_200_000, 2_400_000, 3_600_000],
            p1: [1_300_000, 2_600_000, 3_900_000, 4_200_000],
            extra: ["voltage-states99-sram": [400_000_000, 800_000_000, 1_200_000_000, 1_500_000_000, 1_700_000_000]]
        )
        assertFrequencies(in: tables, [
            ("PCPU0", .pCPU, 3, [1200, 2400, 3600]), ("PCPU1", .pCPU, 4, [1300, 2600, 3900, 4200]),
            ("PCPU100", .pCPU, 4, [1300, 2600, 3900, 4200]), ("GPUPH", .gpu, 5, [400, 800, 1200, 1500, 1700]),
            ("ECPU", .eCPU, 5, nil),
        ])
    }

    func testMultiTableDVFSSelectsCandidateByActiveStateCountWithoutShadowing() throws {
        let tables = parseTables(
            p: [1_200_000, 2_400_000, 3_600_000],
            p1: [1_300_000, 2_600_000, 3_900_000, 4_200_000],
            g: [396_000_000, 528_000_000, 720_000_000, 924_000_000],
            extra: [
                "voltage-states14-sram": [0, 338_000_000, 500_000_000, 700_000_000, 900_000_000, 1_200_000_000, 1_578_000_000],
            ]
        )
        // voltage-states9-sram (4 steps) must not shadow voltage-states14-sram (6 active steps).
        assertFrequencies(in: tables, [
            ("GPUPH", .gpu, 6, [338, 500, 700, 900, 1200, 1578]),
            ("GPUPH", .gpu, 4, [396, 528, 720, 924]),
            ("GPUPH0", .gpu, 6, [338, 500, 700, 900, 1200, 1578]),
            ("PCPU2", .pCPU, 4, [1300, 2600, 3900, 4200]),
            ("GPUPH", .gpu, 5, nil),
        ])

        let gpuStates = ["OFF", "P1", "P2", "P3", "P4", "P5", "P6"]
        let snap = try XCTUnwrap(FrequencySampler.computeSnapshot(
            previous: [gpu("GPUPH", gpuStates, [100, 0, 0, 0, 0, 0, 0])],
            current: [gpu("GPUPH", gpuStates, [500, 10, 0, 0, 0, 0, 5])],
            tables: tables
        ))
        XCTAssertEqual(try XCTUnwrap(snap.gpuMHz), 1578.0, accuracy: 1e-6)
    }

    // MARK: - SoC Layout Fixtures

    func testM1LikeLayoutWithHzTablesAndSingleDigitPerCoreNames() throws {
        let tables = parseTables(
            e: [600_000_000, 972_000_000, 1_332_000_000, 2_064_000_000],
            p: [600_000_000, 1_200_000_000, 1_800_000_000, 2_400_000_000, 3_204_000_000],
            g: [396_000_000, 528_000_000, 720_000_000, 924_000_000, 1_128_000_000, 1_278_000_000]
        )
        let eStates = ["IDLE", "DOWN", "V0", "V1", "V2", "V3"]
        let pStates = ["IDLE", "DOWN", "V0", "V1", "V2", "V3", "V4"]
        let gStates = ["OFF", "P1", "P2", "P3", "P4", "P5", "P6"]

        let prev = [
            complex("ECPU", eStates, [100, 50, 0, 0, 0, 0]),
            complex("PCPU", pStates, [100, 50, 0, 0, 0, 0, 0]),
            core("ECPU0", eStates, [10, 10, 0, 0, 0, 0]),
            core("PCPU0", pStates, [10, 10, 0, 0, 0, 0, 0]),
            gpu("GPUPH", gStates, [500, 0, 0, 0, 0, 0, 0]),
        ]
        let curr = [
            complex("ECPU", eStates, [900, 50, 100, 0, 0, 100]),
            complex("PCPU", pStates, [900, 50, 0, 100, 0, 0, 300]),
            core("ECPU0", eStates, [500, 10, 100, 0, 0, 0]),
            core("PCPU0", pStates, [500, 10, 0, 0, 0, 0, 300]),
            gpu("GPUPH", gStates, [1_000, 50, 0, 10, 0, 0, 0]),
        ]

        let snap = try XCTUnwrap(FrequencySampler.computeSnapshot(previous: prev, current: curr, tables: tables))
        try assertSnapshot(snap, e: (100 * 600 + 100 * 2064) / 200.0, p: (100 * 1200 + 300 * 3204) / 400.0,
                           cpu: (100 * 600 + 300 * 3204) / 400.0, gpu: 720.0)
    }

    func testM4ProLikeLayoutPrefersPerformanceStatesOverVoltageStatesAndWeightsMultiCluster() throws {
        let tables = parseTables(
            e: [1_020_000, 1_788_000, 2_592_000],
            p: [1_260_000, 2_800_000, 4_512_000],
            p1: [1_260_000, 2_800_000, 4_512_000],
            g: [0, 338_000_000, 900_000_000, 1_578_000_000]
        )
        let perf = ["DOWN", "IDLE", "V0P2", "V1P1", "V2P0"]
        let volt = ["V0", "V1", "V2"]
        let gStates = ["OFF", "P1", "P2", "P3"]
        let z3: [Int64] = [0, 0, 0], z5: [Int64] = [0, 0, 0, 0, 0]

        let prev = [
            voltage("ECPU", volt, z3), complex("ECPU", perf, z5),
            voltage("PCPU", volt, z3), complex("PCPU", perf, z5),
            voltage("PCPU1", volt, z3), complex("PCPU1", perf, z5),
            core("ECPU000", perf, z5), core("PCPU000", perf, z5), core("PCPU100", perf, z5),
            gpu("GPUPH", gStates, [0, 0, 0, 0]),
        ]
        let curr = [
            // Voltage states fold huge IDLE time into V0; Performance states must win so IDLE is excluded.
            voltage("ECPU", volt, [99_999, 0, 100]), complex("ECPU", perf, [0, 99_999, 0, 0, 100]),
            voltage("PCPU", volt, [99_999, 0, 300]), complex("PCPU", perf, [0, 99_999, 0, 0, 300]),
            voltage("PCPU1", volt, [100_000, 100, 0]), complex("PCPU1", perf, [0, 100_000, 0, 100, 0]),
            core("ECPU000", perf, [0, 50_000, 0, 0, 100]),
            core("PCPU000", perf, [0, 50_000, 0, 0, 300]),
            core("PCPU100", perf, [0, 50_000, 0, 100, 0]),
            gpu("GPUPH", gStates, [5_000, 20, 0, 5]),
        ]

        let snap = try XCTUnwrap(FrequencySampler.computeSnapshot(previous: prev, current: curr, tables: tables))
        try assertSnapshot(snap, e: 2592.0, p: (300 * 4512 + 100 * 2800) / 400.0,
                           cpu: (100.0 * 2592.0 + 300.0 * 4512.0 + 100.0 * 2800.0) / 500.0, gpu: 1578.0)
    }

    func testUltraMultiDieMultiClusterWeightingAndIdleClusterNeutrality() throws {
        let tables = parseTables(
            e: [700_000_000, 1_400_000_000, 2_400_000_000],
            p: [1_000_000_000, 2_000_000_000, 3_500_000_000],
            g: [400_000_000, 1_000_000_000, 1_400_000_000]
        )
        let states = ["IDLE", "V0", "V1", "V2"]
        let gStates = ["OFF", "P1", "P2", "P3"]
        let z4: [Int64] = [0, 0, 0, 0]

        let prev = [
            complex("DIE_0_ECPU", states, z4), complex("DIE_1_ECPU", states, z4),
            complex("PCPU0", states, z4), complex("PCPU1", states, z4),
            complex("PCPU2", states, z4), complex("PCPU3", states, z4),
            gpu("DIE_0_GPUPH", gStates, z4), gpu("DIE_1_GPUPH", gStates, z4),
        ]
        let curr = [
            complex("DIE_0_ECPU", states, [500, 100, 0, 0]),
            complex("DIE_1_ECPU", states, [500, 0, 0, 300]),
            complex("PCPU0", states, [100, 0, 0, 200]),
            // PCPU1..3 completely idle: must not dilute PCPU0's 3500 MHz!
            complex("PCPU1", states, [99_999, 0, 0, 0]),
            complex("PCPU2", states, [99_999, 0, 0, 0]),
            complex("PCPU3", states, [99_999, 0, 0, 0]),
            gpu("DIE_0_GPUPH", gStates, [500, 10, 0, 0]),
            gpu("DIE_1_GPUPH", gStates, [500, 0, 5, 0]),
        ]

        let snap = try XCTUnwrap(FrequencySampler.computeSnapshot(previous: prev, current: curr, tables: tables))
        try assertSnapshot(snap, e: (100 * 700 + 300 * 2400) / 400.0, p: 3500.0, cpu: 3500.0, gpu: 1000.0)
    }

    // MARK: - Red Lines & Unavailable Cases

    func testGPUCompletelyOffReturnsNilNeverZero() throws {
        let tables = parseTables(e: [1_000_000, 2_000_000], p: [1_500_000, 3_000_000], g: [0, 400_000_000, 1_200_000_000])
        let cpuStates = ["DOWN", "IDLE", "V0", "V1"], gpuStates = ["OFF", "P1", "P2"]

        let snap = try XCTUnwrap(FrequencySampler.computeSnapshot(
            previous: [complex("ECPU", cpuStates, [0, 0, 0, 0]), complex("PCPU", cpuStates, [0, 0, 0, 0]), gpu("GPUPH", gpuStates, [100, 50, 50])],
            current: [complex("ECPU", cpuStates, [0, 0, 100, 0]), complex("PCPU", cpuStates, [0, 0, 0, 100]), gpu("GPUPH", gpuStates, [5_000, 50, 50])],
            tables: tables
        ))
        try assertSnapshot(snap, e: 1000.0, p: 3000.0, cpu: 3000.0, gpu: nil)
    }

    func testIdlePCoresYieldNilOnlyForPCoreWithoutDiscardingECoreCPUOrGPU() throws {
        let tables = parseTables(e: [1_000_000, 2_000_000], p: [1_500_000, 3_000_000], g: [0, 400_000_000, 1_200_000_000])
        let cpuStates = ["DOWN", "IDLE", "V0", "V1"], gpuStates = ["OFF", "P1", "P2"]

        let prev = [
            complex("ECPU", cpuStates, [0, 0, 0, 0]), complex("PCPU", cpuStates, [100, 200, 50, 50]),
            core("ECPU0", cpuStates, [0, 0, 0, 0]), core("PCPU0", cpuStates, [100, 200, 50, 50]),
            gpu("GPUPH", gpuStates, [100, 0, 0]),
        ]
        let curr = [
            complex("ECPU", cpuStates, [0, 500, 100, 100]), complex("PCPU", cpuStates, [1_000, 2_000, 50, 50]),
            core("ECPU0", cpuStates, [0, 500, 0, 200]), core("PCPU0", cpuStates, [1_000, 2_000, 50, 50]),
            gpu("GPUPH", gpuStates, [500, 10, 5]),
        ]

        let snap = try XCTUnwrap(FrequencySampler.computeSnapshot(previous: prev, current: curr, tables: tables))
        try assertSnapshot(snap, e: 1500.0, p: nil, cpu: 2000.0, gpu: 1200.0)

        // Complex-only fallback (no per-core channels): cpuMHz falls back to the active E-core cluster.
        let complexOnlySnap = try XCTUnwrap(
            FrequencySampler.computeSnapshot(previous: [prev[0], prev[1], prev[4]], current: [curr[0], curr[1], curr[4]], tables: tables)
        )
        try assertSnapshot(complexOnlySnap, e: 1500.0, p: nil, cpu: 1500.0, gpu: 1200.0)

        // Both CPU clusters idle while GPU is active: CPU domains are nil, GPU is preserved.
        let gpuOnlySnap = try XCTUnwrap(
            FrequencySampler.computeSnapshot(previous: [prev[1], prev[4]], current: [curr[1], curr[4]], tables: tables)
        )
        try assertSnapshot(gpuOnlySnap, e: nil, p: nil, cpu: nil, gpu: 1200.0)
    }

    func testMismatchedOrResetChannelsReturnNil() throws {
        let tables = parseTables(e: [1_000_000, 2_000_000], p: [1_500_000, 3_000_000])
        let states = ["IDLE", "V0", "V1"], wrongStates = ["IDLE", "V0", "V1", "V2"]

        for (prev, curr) in [
            ([complex("ECPU", states, [0, 500, 500]), complex("PCPU", states, [0, 500, 500])],
             [complex("ECPU", states, [0, 100, 100]), complex("PCPU", states, [0, 100, 100])]),
            ([complex("ECPU", wrongStates, [0, 0, 0, 0]), complex("PCPU", wrongStates, [0, 0, 0, 0])],
             [complex("ECPU", wrongStates, [0, 100, 0, 0]), complex("PCPU", wrongStates, [0, 100, 0, 0])]),
        ] {
            XCTAssertNil(FrequencySampler.computeSnapshot(previous: prev, current: curr, tables: tables))
        }

        // Mismatched DVFS table length on ECPU only isolates ECPU to nil while keeping healthy PCPU.
        let partialSnap = try XCTUnwrap(FrequencySampler.computeSnapshot(
            previous: [complex("ECPU", wrongStates, [0, 0, 0, 0]), complex("PCPU", states, [0, 0, 0])],
            current: [complex("ECPU", wrongStates, [0, 100, 0, 0]), complex("PCPU", states, [0, 100, 0])],
            tables: tables
        ))
        try assertSnapshot(partialSnap, e: nil, p: 1500.0, cpu: 1500.0, gpu: nil)
        for bad in [Self.makeSRAMBlob([0, 0, 0]), Data()] { XCTAssertNil(Tables.parseTable(bad)) }
    }

    func testInt64ResidencyDeltaOverflowIsIgnoredWithoutTrapping() throws {
        let tables = parseTables(e: [1_000_000, 2_000_000])
        let states = ["IDLE", "V0", "V1"]
        let prev = [complex("ECPU", states, [0, Int64.min, 100])]
        let curr = [complex("ECPU", states, [0, Int64.max, 250])]

        let snap = try XCTUnwrap(FrequencySampler.computeSnapshot(previous: prev, current: curr, tables: tables))
        XCTAssertEqual(try XCTUnwrap(snap.eCoreMHz), 2_000.0, accuracy: 1e-6)
    }

    func testCollectSubscriptionsAllowsIndependentCPUAndGPUChannels() throws {
        XCTAssertEqual(try FrequencySampler.collectSubscriptions(groups: ["CPU Stats", "GPU Stats"]) { $0 == "CPU Stats" ? .success("cpu") : .failure(.channels) }, ["cpu"])
        XCTAssertEqual(try FrequencySampler.collectSubscriptions(groups: ["CPU Stats", "GPU Stats"]) { $0 == "GPU Stats" ? .success("gpu") : .failure(.subscription) }, ["gpu"])
        for failure in [FrequencySampler.Unavailable.channels, .subscription] {
            XCTAssertThrowsError(try FrequencySampler.collectSubscriptions(groups: ["CPU Stats", "GPU Stats"]) { _ -> Result<String, FrequencySampler.Unavailable> in .failure(failure) }) {
                XCTAssertEqual($0 as? FrequencySampler.Unavailable, failure)
            }
        }
    }
}
