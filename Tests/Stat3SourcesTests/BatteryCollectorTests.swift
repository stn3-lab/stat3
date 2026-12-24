import Foundation
import IOKit.ps
import XCTest
@testable import Stat3Sources

/// The battery row's pure conversions: which power state, how watts are signed, and what a
/// missing reading looks like. Whether this machine has a battery is hardware, so no test here
/// depends on one.
final class BatteryCollectorTests: XCTestCase {
    func testTheFourPowerStatesAreDistinguished() {
        let cases: [(Bool, Bool, Bool, BatteryStatus.State)] = [
            (true, true, false, .charging), (true, false, true, .charged),
            (true, false, false, .pluggedIn), (false, false, false, .discharging),
        ]
        for (ext, chg, full, expected) in cases {
            XCTAssertEqual(BatteryCollector.state(externalPower: ext, charging: chg, charged: full), expected)
        }
    }

    /// A desktop also exposes `AppleSmartBattery`, but it is empty (measured: every value 0).
    /// Treating the service as a battery would grow a fake `Battery —` row.
    func testAnEmptySmartBatteryServiceIsNotABattery() {
        let cases: [(Bool?, Int?, Bool)] = [
            (false, 0, false), (nil, 0, false), (nil, nil, false), (true, 0, true), (nil, 5_000, true),
        ]
        for (installed, maxCap, expected) in cases {
            XCTAssertEqual(BatteryCollector.isBatteryPresent(installed: installed, maximumCapacity: maxCap), expected)
        }
    }

    func testPercentIsCurrentOverMaximum() {
        let cases: [(Int?, Int?, Int?)] = [
            (80, 100, 80), (4_000, 5_000, 80), (120, 100, 100),
            (80, nil, nil), (80, 0, nil), (nil, 100, nil),
        ]
        for (current, maximum, expected) in cases {
            XCTAssertEqual(BatteryCollector.percent(current: current, maximum: maximum), expected)
        }
    }

    /// The sign follows the state, not the driver: charging is positive, discharging negative.
    func testWattsTakeTheSignFromTheState() {
        let valid: [(Int, Int, BatteryStatus.State, Double)] = [
            (12_000, -1_500, .charging, 18), (12_000, 1_000, .discharging, -12), (12_000, -800, .pluggedIn, -9.6),
        ]
        for (mv, ma, state, expected) in valid {
            XCTAssertEqual(BatteryCollector.watts(voltageMillivolts: mv, amperageMilliamps: ma, state: state) ?? 0, expected, accuracy: 0.001)
        }
        XCTAssertNil(BatteryCollector.watts(voltageMillivolts: 0, amperageMilliamps: 1_000, state: .charging))
        XCTAssertNil(BatteryCollector.watts(voltageMillivolts: 12_000, amperageMilliamps: 0, state: .discharging))
    }

    /// IOPS' `-1` (calculating) / `-2` (unknown) are not times.
    func testSentinelMinutesAreNotATime() {
        for (raw, expected) in [(-1, nil), (-2, nil), (0, nil), (42, 42)] as [(Int, Int?)] {
            XCTAssertEqual(BatteryCollector.minutes(raw), expected)
        }
        for (mins, expected) in [(221, "3:41"), (42, "0:42"), (nil, nil), (0, nil)] as [(Int?, String?)] {
            XCTAssertEqual(BatteryStatus.timeText(mins), expected)
        }
    }

    /// IORegistry numbers arrive as `NSNumber` or as little-endian `Data`; a negative `Amperage`
    /// stored as an unsigned 32-bit value has to be reinterpreted, not read as a huge number.
    func testIntegerReadsBothIORegistryForms() {
        var negative = Int32(-500)
        let cases: [(Any, Int?)] = [
            (NSNumber(value: 4_920), 4_920), (Data(bytes: &negative, count: 4), -500),
            (Data([0x34, 0x12]), 0x1234), ("not a number", nil),
        ]
        for (input, expected) in cases { XCTAssertEqual(BatteryCollector.int(input), expected) }
    }

    func testIntegerReadsNonZeroStartIndexDataSlices() {
        let buffer = Data([0xAA, 0x2A, 0x34, 0x12, 0x0C, 0xFE, 0xFF, 0xFF, 0x01, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        XCTAssertGreaterThan(buffer[1..<2].startIndex, 0)
        for (range, expected) in [(1..<2, 0x2A), (2..<4, 0x1234), (4..<8, -500), (8..<16, 0x0201)] {
            XCTAssertEqual(BatteryCollector.int(buffer[range]), expected)
        }
    }

    private func probeAbsent(_ collector: BatteryCollector, at date: Date, walks: inout Int) -> BatteryStatus? {
        collector.read(now: date, readPowerSources: { nil }, readSmartBattery: {
            walks += 1
            return nil
        })
    }

    func testDesktopMacSkipsRepeatedSmartBatteryWalksUntilBackoffExpires() {
        let collector = BatteryCollector(), start = Date(timeIntervalSince1970: 1_000)
        var smartWalks = 0
        XCTAssertNil(probeAbsent(collector, at: start, walks: &smartWalks))
        XCTAssertEqual(smartWalks, 1)

        // Subsequent slow ticks inside the backoff window skip the IOKit walk.
        for offset in [4.0, 8.0, 60.0, 299.0] {
            XCTAssertNil(probeAbsent(collector, at: start.addingTimeInterval(offset), walks: &smartWalks))
        }
        XCTAssertEqual(smartWalks, 1)

        // Once the backoff elapses, a single re-check runs cleanly.
        _ = probeAbsent(collector, at: start.addingTimeInterval(BatteryCollector.absentRecheckInterval), walks: &smartWalks)
        XCTAssertEqual(smartWalks, 2)
    }

    func testBackwardWallClockJumpExpiresAbsentBatteryBackoff() {
        let collector = BatteryCollector(), start = Date(timeIntervalSince1970: 5_000)
        var smartWalks = 0
        _ = probeAbsent(collector, at: start, walks: &smartWalks)
        XCTAssertEqual(smartWalks, 1)

        // Backward wall-clock jump treats the backoff as expired rather than stalling for hours.
        let jumped = start.addingTimeInterval(-3_600)
        _ = probeAbsent(collector, at: jumped, walks: &smartWalks)
        XCTAssertEqual(smartWalks, 2)

        // Backoff is re-armed from the jumped timestamp.
        _ = probeAbsent(collector, at: jumped.addingTimeInterval(10), walks: &smartWalks)
        XCTAssertEqual(smartWalks, 2)
    }

    private func iopsDescription(
        power: String? = nil, charging: Bool, charged: Bool? = nil, current: Int = 80, timeToFull: Int? = nil, timeToEmpty: Int? = nil
    ) -> [String: Any] {
        ([kIOPSTypeKey: kIOPSInternalBatteryType, kIOPSIsChargingKey: charging, kIOPSCurrentCapacityKey: current, kIOPSMaxCapacityKey: 100,
          kIOPSPowerSourceStateKey: power as Any?, kIOPSIsChargedKey: charged, kIOPSTimeToFullChargeKey: timeToFull, kIOPSTimeToEmptyKey: timeToEmpty] as [String: Any?]).compactMapValues { $0 }
    }

    private func smartDict(
        external: Bool? = nil, charging: Bool = false, charged: Bool? = nil, current: Int = 75, voltage: Int? = nil, amperage: Int? = nil, instantAmperage: Int? = nil
    ) -> [String: Any] {
        (["BatteryInstalled": true, "IsCharging": charging, "CurrentCapacity": current, "MaxCapacity": 100,
          "ExternalConnected": external as Any?, "FullyCharged": charged, "Voltage": voltage, "Amperage": amperage, "InstantAmperage": instantAmperage] as [String: Any?]).compactMapValues { $0 }
    }

    func testPowerSourceMinutesRemainingOnlyReportedWhenChargingOrDischarging() throws {
        let cases: [(String, Bool, Bool, BatteryStatus.State, Int?)] = [
            (kIOPSACPowerValue, false, true, .charged, nil),
            (kIOPSACPowerValue, false, false, .pluggedIn, nil),
            (kIOPSACPowerValue, true, false, .charging, 45),
            (kIOPSBatteryPowerValue, false, false, .discharging, 210),
        ]
        for (power, charging, charged, expectedState, expectedMinutes) in cases {
            let status = try XCTUnwrap(BatteryCollector.powerSourceStatus(
                from: iopsDescription(power: power, charging: charging, charged: charged, timeToFull: 45, timeToEmpty: 210)
            ))
            XCTAssertEqual(status.state, expectedState)
            XCTAssertEqual(status.minutesRemaining, expectedMinutes)
        }
    }

    func testSmartBatteryStatusReadsFullyChargedFlag() throws {
        for (charged, current, expectedState) in [(true, 100, BatteryStatus.State.charged), (false, 80, .pluggedIn)] {
            let status = try XCTUnwrap(BatteryCollector.smartBatteryStatus(from: smartDict(external: true, charged: charged, current: current)))
            XCTAssertEqual(status.state, expectedState)
            XCTAssertEqual(status.percent, current)
            XCTAssertNil(status.minutesRemaining)
        }
    }

    func testZeroAmperageFallsBackToInstantAmperage() throws {
        for (amperage, instant, expectedWatts) in [(0, -1_500, -18.0 as Double?), (-800, -1_500, -9.6), (0, 0, nil)] {
            let status = try XCTUnwrap(BatteryCollector.smartBatteryStatus(
                from: smartDict(external: false, voltage: 12_000, amperage: amperage, instantAmperage: instant)
            ))
            if let expectedWatts {
                XCTAssertEqual(try XCTUnwrap(status.watts), expectedWatts, accuracy: 0.001)
            } else {
                XCTAssertNil(status.watts)
            }
        }
        let charging = try XCTUnwrap(BatteryCollector.powerSourceStatus(
            from: iopsDescription(power: kIOPSACPowerValue, charging: true, current: 60),
            smartBattery: { ["Voltage": 12_000, "Amperage": 0, "InstantAmperage": 1_200] }
        ))
        XCTAssertEqual(try XCTUnwrap(charging.watts), 14.4, accuracy: 0.001)
    }

    func testMissingExternalPowerReportsUnknownUnlessCharging() throws {
        for (charging, charged, expected) in [(false, false, BatteryStatus.State.unknown), (false, true, .unknown), (true, false, .charging)] {
            XCTAssertEqual(BatteryCollector.state(externalPower: nil, charging: charging, charged: charged), expected)
        }
        let iopsUnknown = try XCTUnwrap(BatteryCollector.powerSourceStatus(from: iopsDescription(charging: false, current: 70, timeToEmpty: 180)))
        XCTAssertEqual(iopsUnknown.state, .unknown)
        XCTAssertNil(iopsUnknown.minutesRemaining)
        XCTAssertEqual(try XCTUnwrap(BatteryCollector.powerSourceStatus(from: iopsDescription(charging: true, current: 70))).state, .charging)
        XCTAssertEqual(try XCTUnwrap(BatteryCollector.smartBatteryStatus(from: smartDict(charging: false, current: 70))).state, .unknown)
    }
}
