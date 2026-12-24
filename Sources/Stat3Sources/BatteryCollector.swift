import Foundation
import IOKit
import IOKit.ps

/// Built-in battery state (`nil` on desktops). Uses `IOPSCopyPowerSourcesInfo`, falling back to `AppleSmartBattery`.
public struct BatteryStatus: Hashable, Sendable {
    public enum State: String, Hashable, Sendable { case charging, discharging, charged, pluggedIn, unknown }

    public let percent: Int?, state: State, watts: Double?, minutesRemaining: Int?

    public init(percent: Int?, state: State, watts: Double?, minutesRemaining: Int?) {
        (self.percent, self.state, self.watts, self.minutesRemaining) = (percent, state, watts, minutesRemaining)
    }

    public static func timeText(_ minutes: Int?) -> String? {
        guard let minutes, minutes > 0 else { return nil }
        return String(format: "%d:%02d", minutes / 60, minutes % 60)
    }
}

/// The built-in battery, read without privilege. A desktop returns `nil`.
public final class BatteryCollector {
    static let absentRecheckInterval: TimeInterval = 300
    private var smartBatteryAbsentAt: Date?

    public init() {}

    public func read(now: Date = Date()) -> BatteryStatus? {
        read(now: now, readPowerSources: readPowerSources, readSmartBattery: { self.smartBattery().flatMap(Self.smartBatteryStatus(from:)) })
    }

    func read(now: Date, readPowerSources: () -> BatteryStatus?, readSmartBattery: () -> BatteryStatus?) -> BatteryStatus? {
        if let status = readPowerSources() {
            smartBatteryAbsentAt = nil
            return status
        }
        // Desktop Macs have no battery; back off repeated `AppleSmartBattery` IOKit walks,
        // treating backward wall-clock jumps (`now < absentAt`) as expired so NTP steps never stall.
        if let absentAt = smartBatteryAbsentAt, (0..<Self.absentRecheckInterval).contains(now.timeIntervalSince(absentAt)) { return nil }
        let status = readSmartBattery()
        smartBatteryAbsentAt = status == nil ? now : nil
        return status
    }

    private func readPowerSources() -> BatteryStatus? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            if let description = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
               let status = Self.powerSourceStatus(from: description, smartBattery: smartBattery) { return status }
        }
        return nil
    }

    static func powerSourceStatus(from description: [String: Any], smartBattery: () -> [String: Any]? = { nil }) -> BatteryStatus? {
        // Only the internal battery counts; an entry without `Type` is judged by capacity.
        let maximum = int(description[kIOPSMaxCapacityKey]) ?? 0
        if let type = description[kIOPSTypeKey] as? String {
            if type != kIOPSInternalBatteryType { return nil }
        } else if maximum <= 0 { return nil }

        let externalPower: Bool? = (description[kIOPSPowerSourceStateKey] as? String).flatMap {
            $0 == kIOPSACPowerValue ? true : ($0 == kIOPSBatteryPowerValue ? false : nil)
        }
        let state = state(externalPower: externalPower, charging: description[kIOPSIsChargingKey] as? Bool ?? false, charged: description[kIOPSIsChargedKey] as? Bool ?? false)
        let watts = watts(voltageMillivolts: int(description[kIOPSVoltageKey]), amperageMilliamps: int(description[kIOPSCurrentKey]), state: state)
            ?? smartBattery().flatMap { smartBatteryWatts(from: $0, state: state) }
        let minutesKey: String? = state == .charging ? kIOPSTimeToFullChargeKey : (state == .discharging ? kIOPSTimeToEmptyKey : nil)
        return BatteryStatus(
            percent: percent(current: int(description[kIOPSCurrentCapacityKey]), maximum: maximum),
            state: state, watts: watts, minutesRemaining: minutesKey.flatMap { minutes(int(description[$0])) }
        )
    }

    static func smartBatteryStatus(from battery: [String: Any]) -> BatteryStatus? {
        guard isBatteryPresent(installed: boolean(battery["BatteryInstalled"]), maximumCapacity: int(battery["MaxCapacity"])) else { return nil }
        let state = state(externalPower: boolean(battery["ExternalConnected"]), charging: boolean(battery["IsCharging"]) ?? false, charged: boolean(battery["FullyCharged"]) ?? false)
        return BatteryStatus(percent: percent(current: int(battery["CurrentCapacity"]), maximum: int(battery["MaxCapacity"])), state: state, watts: smartBatteryWatts(from: battery, state: state), minutesRemaining: nil)
    }

    private static func smartBatteryWatts(from battery: [String: Any], state: BatteryStatus.State) -> Double? {
        let amperage = int(battery["Amperage"]).flatMap { $0 != 0 ? $0 : nil } ?? int(battery["InstantAmperage"])
        return watts(voltageMillivolts: int(battery["Voltage"]), amperageMilliamps: amperage, state: state)
    }

    private func smartBattery() -> [String: Any]? { IOKitSupport.properties(matching: IOServiceMatching("AppleSmartBattery")) }

    static func isBatteryPresent(installed: Bool?, maximumCapacity: Int?) -> Bool { (installed ?? false) || (maximumCapacity ?? 0) > 0 }

    /// Plugged in, not charging and not full = paused charging; missing power-source flag without charging reports `.unknown`.
    static func state(externalPower: Bool?, charging: Bool, charged: Bool) -> BatteryStatus.State {
        if charging { return .charging }
        guard let externalPower else { return .unknown }
        return externalPower ? (charged ? .charged : .pluggedIn) : .discharging
    }

    static func percent(current: Int?, maximum: Int?) -> Int? {
        guard let current, let maximum, maximum > 0 else { return nil }
        return min(100, max(0, Int((Double(current) / Double(maximum) * 100).rounded())))
    }

    static func watts(voltageMillivolts: Int?, amperageMilliamps: Int?, state: BatteryStatus.State) -> Double? {
        guard let voltage = voltageMillivolts, let amperage = amperageMilliamps, voltage > 0, amperage != 0 else { return nil }
        let raw = Double(voltage) * Double(amperage) / 1_000_000
        return state == .charging ? abs(raw) : (state == .discharging ? -abs(raw) : raw)
    }

    /// IOPS' `-1` (calculating) / `-2` (unknown) are not times.
    static func minutes(_ value: Int?) -> Int? { value.flatMap { $0 > 0 ? $0 : nil } }

    /// Registry properties arrive as `CFNumber` or little-endian `Data`; unsigned 32-bit negative `Amperage` reinterprets as Int32.
    static func int(_ value: Any?) -> Int? {
        if let raw = (value as? NSNumber)?.int64Value {
            return (raw > Int64(Int32.max) && raw <= Int64(UInt32.max)) ? Int(Int32(truncatingIfNeeded: raw)) : Int(raw)
        }
        guard let data = value as? Data else { return nil }
        func loadLE<T: FixedWidthInteger>(_ type: T.Type) -> Int { Int(T(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(as: type) })) }
        return switch data.count {
        case 1: data.first.map(Int.init)
        case 2: loadLE(Int16.self)
        case 4: loadLE(Int32.self)
        case 8: loadLE(Int64.self)
        default: nil
        }
    }

    static func boolean(_ value: Any?) -> Bool? { (value as? NSNumber)?.boolValue ?? (value as? Bool) }
}
