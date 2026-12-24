import Foundation
import IOKit
import Stat3Model

// Reading AppleSMC does not need root; only writing fan speeds does. This keeps the no-root and
// no-subprocess rules: temperature and fan readings come straight from the SMC user client.

private let kernelIndexSMC: UInt32 = 2
private let cmdReadBytes: UInt8 = 5, cmdReadIndex: UInt8 = 8, cmdReadKeyInfo: UInt8 = 9

/// Fixed 32-byte inline payload matching C's `SMCBytes_t` (4-byte aligned at offset 48 of `SMCKeyData`).
private struct SMCBytes {
    var w0: UInt32 = 0, w1: UInt32 = 0, w2: UInt32 = 0, w3: UInt32 = 0
    var w4: UInt32 = 0, w5: UInt32 = 0, w6: UInt32 = 0, w7: UInt32 = 0
}
private struct SMCVers {
    var major: UInt8 = 0, minor: UInt8 = 0, build: UInt8 = 0, reserved: UInt8 = 0
    var release: UInt16 = 0
}
private struct SMCPLimitData {
    var version: UInt16 = 0, length: UInt16 = 0
    var cpuPLimit: UInt32 = 0, gpuPLimit: UInt32 = 0, memPLimit: UInt32 = 0
}
private struct SMCKeyInfo {
    var dataSize: UInt32 = 0, dataType: UInt32 = 0
    // C pads the struct to 12 bytes; Swift does not. Without these the fields after it shift.
    var dataAttributes: UInt8 = 0, padding0: UInt8 = 0, padding1: UInt8 = 0, padding2: UInt8 = 0
}

/// Field order mirrors C's `SMCKeyData_t` (80 bytes). A wrong order reads garbage.
private struct SMCKeyData {
    var key: UInt32 = 0, vers = SMCVers(), pLimitData = SMCPLimitData(), keyInfo = SMCKeyInfo()
    var result: UInt8 = 0, status: UInt8 = 0, data8: UInt8 = 0, data32: UInt32 = 0, bytes = SMCBytes()
}

/// Unprivileged `AppleSMC` reader; caches key types/sizes and enumerated keys for the process lifetime.
public final class SMCReader {
    private enum ValueType {
        case flt, sp78, fpe2, ui8, ui16, ui32, si8, si16, other

        init(rawType: String) {
            var trimmed = rawType[...]
            while trimmed.first == " " { trimmed = trimmed.dropFirst() }
            while trimmed.last == " " { trimmed = trimmed.dropLast() }
            switch trimmed {
            case "flt": self = .flt
            case "sp78": self = .sp78
            case "fpe2": self = .fpe2
            case "ui8": self = .ui8
            case "ui16": self = .ui16
            case "ui32": self = .ui32
            case "si8": self = .si8
            case "si16": self = .si16
            default: self = .other
            }
        }
    }

    private struct KeyInfo { let code: UInt32, type: String, valueType: ValueType, size: UInt32 }

    private var connection: io_connect_t = 0, cachedKeys: [String]?, cachedKeyInfo: [String: KeyInfo] = [:]
    private static let expectedSize = 80
    public static var structSize: Int { MemoryLayout<SMCKeyData>.stride }

    public init?() {
        guard MemoryLayout<SMCKeyData>.stride == Self.expectedSize else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var connect: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &connect) == KERN_SUCCESS else { return nil }
        connection = connect
    }

    deinit { if connection != 0 { IOServiceClose(connection) } }

    private func resolveKeyInfo(_ key: String) -> KeyInfo? {
        if let cached = cachedKeyInfo[key] { return cached }
        guard let code = Self.fourCharCode(key),
              let output = callSMC(key: code, data8: cmdReadKeyInfo),
              output.keyInfo.dataSize > 0, output.keyInfo.dataSize <= 32 else { return nil }
        let type = Self.fourCharString(output.keyInfo.dataType)
        let info = KeyInfo(code: code, type: type, valueType: ValueType(rawType: type), size: output.keyInfo.dataSize)
        cachedKeyInfo[key] = info
        return info
    }

    public func read(_ key: String) -> (type: String, bytes: [UInt8])? {
        guard let info = resolveKeyInfo(key),
              var readOutput = callSMC(key: info.code, dataSize: info.size, data8: cmdReadBytes) else { return nil }
        return (info.type, withUnsafeBytes(of: &readOutput.bytes) { Array($0.prefix(Int(info.size))) })
    }

    /// Reads and decodes a numeric SMC key directly from the stack reply without `[UInt8]` heap allocation.
    func readDouble(_ key: String) -> Double? {
        guard let info = resolveKeyInfo(key),
              var readOutput = callSMC(key: info.code, dataSize: info.size, data8: cmdReadBytes) else { return nil }
        return withUnsafeBytes(of: &readOutput.bytes) { Self.decode($0, count: Int(info.size), valueType: info.valueType) }
    }

    /// Enumerates every key name. The SMC is index based: ask `#KEY` for the count, then read the
    /// name at each index.
    public func allKeys() -> [String] {
        if let cachedKeys { return cachedKeys }
        guard let head = read("#KEY"), let total = Self.bigEndian(head.bytes, as: UInt32.self),
              total > 0, total < 20_000 else { return [] }
        let keys = (0..<total).compactMap { index -> String? in
            guard let output = callSMC(data8: cmdReadIndex, data32: index) else { return nil }
            let name = Self.fourCharString(output.key)
            return name.isEmpty ? nil : name
        }
        if !keys.isEmpty { cachedKeys = keys }
        return keys
    }

    public static func decode(_ bytes: [UInt8], type: String) -> Double? {
        bytes.withUnsafeBytes { decode($0, count: bytes.count, valueType: ValueType(rawType: type)) }
    }

    private static func decode(_ raw: UnsafeRawBufferPointer, count: Int, valueType: ValueType) -> Double? {
        switch valueType {
        case .flt:
            guard count >= 4 else { return nil }
            let bits = UInt32(littleEndian: raw.loadUnaligned(as: UInt32.self))
            let value = Double(Float(bitPattern: bits))
            return value.isFinite ? value : nil
        case .sp78: return bigEndian(raw, count: count, as: UInt16.self).map { Double(Int16(bitPattern: $0)) / 256 }
        case .fpe2: return bigEndian(raw, count: count, as: UInt16.self).map { Double($0) / 4 }
        case .ui8:  return count >= 1 ? Double(raw[0]) : nil
        case .ui16: return bigEndian(raw, count: count, as: UInt16.self).map(Double.init)
        case .ui32: return bigEndian(raw, count: count, as: UInt32.self).map(Double.init)
        case .si8:  return count >= 1 ? Double(Int8(bitPattern: raw[0])) : nil
        case .si16: return bigEndian(raw, count: count, as: UInt16.self).map { Double(Int16(bitPattern: $0)) }
        case .other: return nil
        }
    }

    private static func bigEndian<T: UnsignedInteger & FixedWidthInteger>(_ bytes: [UInt8], as _: T.Type = T.self) -> T? {
        bytes.withUnsafeBytes { bigEndian($0, count: bytes.count, as: T.self) }
    }

    private static func bigEndian<T: UnsignedInteger & FixedWidthInteger>(_ raw: UnsafeRawBufferPointer, count: Int, as _: T.Type = T.self) -> T? {
        let width = MemoryLayout<T>.size
        guard count >= width else { return nil }
        return T(bigEndian: raw.loadUnaligned(as: T.self))
    }

    private func callSMC(key: UInt32 = 0, dataSize: UInt32 = 0, data8: UInt8, data32: UInt32 = 0) -> SMCKeyData? {
        var input = SMCKeyData(key: key, keyInfo: SMCKeyInfo(dataSize: dataSize), data8: data8, data32: data32)
        var output = SMCKeyData(), outputSize = MemoryLayout<SMCKeyData>.stride
        let status = withUnsafeBytes(of: &input) { rawInput in
            withUnsafeMutableBytes(of: &output) {
                IOConnectCallStructMethod(connection, kernelIndexSMC, rawInput.baseAddress, Self.expectedSize, $0.baseAddress, &outputSize)
            }
        }
        return Self.isValidResponse(status: status, result: output.result, outputSize: outputSize) ? output : nil
    }

    static func isValidResponse(status: kern_return_t, result: UInt8, outputSize: Int) -> Bool { status == KERN_SUCCESS && result == 0 && outputSize == expectedSize }
    private static func fourCharCode(_ text: String) -> UInt32? { text.utf8.count == 4 ? text.utf8.reduce(0) { $0 << 8 | UInt32($1) } : nil }
    private static func fourCharString(_ code: UInt32) -> String {
        let b0 = UInt8((code >> 24) & 0xFF), b1 = UInt8((code >> 16) & 0xFF), b2 = UInt8((code >> 8) & 0xFF), b3 = UInt8(code & 0xFF)
        guard b0 >= 32, b0 < 127, b1 >= 32, b1 < 127, b2 >= 32, b2 < 127, b3 >= 32, b3 < 127 else { return "" }
        var bytes = (b0, b1, b2, b3)
        return withUnsafeBytes(of: &bytes) { String(decoding: $0, as: UTF8.self) }
    }
}

/// One temperature sensor. `celsius` is `nil` when the named sensor exists on this machine but the
/// SMC returned a placeholder this pass; the row stays and the panel writes "—".
public struct SensorReading: Equatable, Sendable {
    public let key: String, name: String, celsius: Double?
    public init(key: String, name: String, celsius: Double?) { (self.key, self.name, self.celsius) = (key, name, celsius) }
}

protocol SMCReading {
    func read(_ key: String) -> (type: String, bytes: [UInt8])?
    func readDouble(_ key: String) -> Double?
    func allKeys() -> [String]
}

extension SMCReading {
    func readDouble(_ key: String) -> Double? {
        read(key).flatMap { SMCReader.decode($0.bytes, type: $0.type) }
    }
}

extension SMCReader: SMCReading {}

/// One readable fan, tagged with its real SMC index (`0` for `F0Ac`, …, `10` for `FAAc`, `15` for
/// `FFAc`) so a transient read failure on an earlier fan never shifts later fans' identities.
public struct FanReading: Equatable, Sendable {
    public let index: Int, rpm: Double, maxRPM: Double?
    public init(index: Int, rpm: Double, maxRPM: Double? = nil) { (self.index, self.rpm, self.maxRPM) = (index, rpm, maxRPM) }
}

public struct ThermalSnapshot: Equatable, Sendable {
    public let cpuCelsius, gpuCelsius: Double?
    /// Fan count reported by SMC `FNum` (clamped), or `nil` when `FNum` was unreadable.
    /// `0` distinguishes a fanless Mac (`.unsupported`) from a failed read (`.noData`).
    public let fanCount: Int?
    public let fans: [FanReading]
    /// The rows the temperature section lists. With a name table this is the table's order and
    /// every row is present; without one it is what could be read, named by family.
    public let sensors: [SensorReading]

    public init(
        cpuCelsius: Double?, gpuCelsius: Double?, fanCount: Int? = nil,
        fans: [FanReading], sensors: [SensorReading] = []
    ) {
        (self.cpuCelsius, self.gpuCelsius, self.fanCount, self.fans, self.sensors) =
            (cpuCelsius, gpuCelsius, fanCount, fans, sensors)
    }
}

/// Averages the P/E core sensors into CPU temperature and the GPU family into GPU temperature.
/// Values outside 10–120 °C are placeholders on the SMC bus and are skipped rather than averaged in.
public final class ThermalSampler {
    static let maxFanCount = 16
    private static let validTemperatureRange: ClosedRange<Double> = 10...120
    private static let fanActualKeys = (0..<maxFanCount).map { "F\(String($0, radix: 16, uppercase: true))Ac" }
    private static let fanMaxKeys = (0..<maxFanCount).map { "F\(String($0, radix: 16, uppercase: true))Mx" }

    private let smc: (any SMCReading)?
    private var cachedTemperatureKeys: [String]?
    private var cachedFanMaxRPMs: [Int: Double] = [:]
    /// The per-machine name table. With one, only its keys are read (19 reads instead of ~270),
    /// and the CPU / GPU averages use exactly the cores and GPUs it names — placeholder keys never
    /// dilute them.
    private let nameTable: [SensorNameTable.Entry]?

    public convenience init(model: String? = Sysctl.modelIdentifier()) { self.init(smc: SMCReader(), model: model) }

    init(smc: (any SMCReading)?, model: String?) {
        self.smc = smc
        self.nameTable = SensorNameTable.entries(forModel: model)
    }

    public func sample() -> ThermalSnapshot? {
        guard let smc else { return nil }
        var cpuSum = 0.0, cpuCount = 0, gpuSum = 0.0, gpuCount = 0, hasAnyTemperature = false
        var readings: [SensorReading] = []
        readings.reserveCapacity(nameTable?.count ?? cachedTemperatureKeys?.count ?? 0)

        func readNumber(_ key: String) -> Double? {
            smc.readDouble(key).flatMap { $0.isFinite ? $0 : nil }
        }
        func readTemperature(_ key: String) -> Double? { readNumber(key).flatMap { Self.validTemperatureRange.contains($0) ? $0 : nil } }
        func recordSensor(key: String, name: String, celsius: Double?) {
            readings.append(SensorReading(key: key, name: name, celsius: celsius))
            guard let celsius else { return }
            hasAnyTemperature = true
            switch key.dropFirst().first {
            case "p", "e":
                cpuSum += celsius
                cpuCount += 1
            case "g":
                gpuSum += celsius
                gpuCount += 1
            default: break
            }
        }

        if let nameTable {
            for entry in nameTable { recordSensor(key: entry.key, name: entry.name, celsius: readTemperature(entry.key)) }
        } else {
            let keys = cachedTemperatureKeys ?? smc.allKeys().filter(Self.isTemperatureKey).sorted()
            if cachedTemperatureKeys == nil, !keys.isEmpty { cachedTemperatureKeys = keys }
            for key in keys {
                if let celsius = readTemperature(key) { recordSensor(key: key, name: Self.fallbackName(for: key), celsius: celsius) }
            }
        }

        let fanCount = readNumber("FNum").flatMap(Self.clampedFanCount)
        let fans: [FanReading] = (0..<(fanCount ?? 0)).compactMap { index in
            guard let rpm = readNumber(Self.fanActualKeys[index]), rpm >= 0 else { return nil }
            let maxRPM = cachedFanMaxRPMs[index] ?? readNumber(Self.fanMaxKeys[index]).flatMap { $0 > 0 ? $0 : nil }
            if let maxRPM { cachedFanMaxRPMs[index] = maxRPM }
            return FanReading(index: index, rpm: rpm, maxRPM: maxRPM)
        }
        guard cpuCount > 0 || gpuCount > 0 || !fans.isEmpty || hasAnyTemperature || fanCount == 0 else { return nil }
        return ThermalSnapshot(
            cpuCelsius: cpuCount > 0 ? cpuSum / Double(cpuCount) : nil,
            gpuCelsius: gpuCount > 0 ? gpuSum / Double(gpuCount) : nil,
            fanCount: fanCount, fans: fans, sensors: readings
        )
    }

    static func clampedFanCount(_ raw: Double) -> Int? { raw.isFinite ? Int(min(Double(maxFanCount), max(0, raw))) : nil }

    /// Without a table, only the family is ours to name. Anything else keeps its SMC key — an
    /// invented physical location would be a fake reading.
    static func fallbackName(for key: String) -> String {
        switch key.dropFirst().first {
        case "p": "CPU P-core \(key)"
        case "e": "CPU E-core \(key)"
        case "g": "GPU \(key)"
        default: key
        }
    }

    private static func isTemperatureKey(_ key: String) -> Bool {
        key.count >= 4 && key.first == "T" && key.dropFirst().first.map("pgeas".contains) == true && key.dropFirst(2).allSatisfy(\.isHexDigit)
    }
}
