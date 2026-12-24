import Foundation

/// A string-backed identifier that encodes as a bare JSON string.
public protocol StringIdentifier:
    RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible, ExpressibleByStringLiteral
where RawValue == String {
    init(rawValue: String)
}

public extension StringIdentifier {
    init(stringLiteral value: String) { self.init(rawValue: value) }
    init(from decoder: Decoder) throws { self.init(rawValue: try decoder.singleValueContainer().decode(String.self)) }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
    var description: String { rawValue }

    var isValid: Bool {
        !rawValue.isEmpty && rawValue.count <= 128
            && rawValue.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "._:-".contains($0)) }
    }
}

/// The producer of a set of metrics: the local machine, a paired host, or the OTLP receiver.
public struct SourceID: StringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// One machine or process identity inside a source.
public struct ResourceID: StringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

/// An OpenTelemetry metric name, such as `system.cpu.utilization`.
public struct MetricName: StringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var isValid: Bool { Self.isValid(rawValue) }

    /// Dot-separated, ASCII segments. No empty segment, whitespace or leading/trailing dot.
    public static func isValid(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 255 else { return false }
        let segments = name.split(separator: ".", omittingEmptySubsequences: false)
        return !segments.isEmpty && segments.allSatisfy { segment in
            !segment.isEmpty && segment.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        }
    }
}

/// Pure-Swift deterministic FNV-1a 64-bit hashing for stable IDs across launches.
public enum StableHash {
    public static let fnv1a64OffsetBasis: UInt64 = 0xcbf2_9ce4_8422_2325, fnv1a64Prime: UInt64 = 0x0000_0100_0000_01b3

    public static func fnv1a64(_ bytes: some Sequence<UInt8>, seed: UInt64 = fnv1a64OffsetBasis) -> UInt64 {
        var hash = seed
        update(&hash, bytes: bytes)
        return hash
    }
    public static func fnv1a64(_ text: String, seed: UInt64 = fnv1a64OffsetBasis) -> UInt64 { fnv1a64(text.utf8, seed: seed) }
    public static func update(_ hash: inout UInt64, bytes: some Sequence<UInt8>) {
        for byte in bytes { hash = (hash ^ UInt64(byte)) &* fnv1a64Prime }
    }
    public static func update(_ hash: inout UInt64, text: String) { update(&hash, bytes: text.utf8) }
}

/// String attributes attached to a metric or series; keys sort canonically so order never affects identity.
public struct MetricAttributes: Hashable, Sendable, Codable, ExpressibleByDictionaryLiteral {
    private static let emptyCanonicalJSON = "{}"
    private static let emptyHash = computeHash(emptyCanonicalJSON)

    public static let empty = MetricAttributes()

    public private(set) var values: [String: String]
    /// Stable form used for identity, logging and database keys.
    public private(set) var canonicalJSON: String
    private var cachedHash: Int

    public init(_ values: [String: String] = [:]) {
        self.values = values
        (self.canonicalJSON, self.cachedHash) = Self.cache(for: values)
    }

    public init(dictionaryLiteral elements: (String, String)...) {
        self.init(Dictionary(elements, uniquingKeysWith: { _, new in new }))
    }

    public subscript(key: String) -> String? {
        get { values[key] }
        set {
            guard values[key] != newValue else { return }
            values[key] = newValue
            (canonicalJSON, cachedHash) = Self.cache(for: values)
        }
    }

    public var isEmpty: Bool { values.isEmpty }
    public static func == (lhs: MetricAttributes, rhs: MetricAttributes) -> Bool {
        lhs.cachedHash == rhs.cachedHash && lhs.canonicalJSON == rhs.canonicalJSON
    }
    public func hash(into hasher: inout Hasher) { hasher.combine(cachedHash) }

    public init(from decoder: Decoder) throws {
        self.init(try decoder.singleValueContainer().decode([String: String].self))
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(values)
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func cache(for values: [String: String]) -> (String, Int) {
        guard !values.isEmpty else { return (emptyCanonicalJSON, emptyHash) }
        let json = encodeCanonicalJSON(values)
        return (json, computeHash(json))
    }

    private static func encodeCanonicalJSON(_ values: [String: String]) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(values.count * 16 + 2)
        bytes.append(0x7B) // {
        if values.count == 1, let (key, value) = values.first {
            appendJSONString(key, to: &bytes)
            bytes.append(0x3A) // :
            appendJSONString(value, to: &bytes)
        } else {
            let sorted = values.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
            for (index, entry) in sorted.enumerated() {
                if index > 0 { bytes.append(0x2C) } // ,
                appendJSONString(entry.key, to: &bytes)
                bytes.append(0x3A) // :
                appendJSONString(entry.value, to: &bytes)
            }
        }
        bytes.append(0x7D) // }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func appendJSONString(_ string: String, to bytes: inout [UInt8]) {
        bytes.append(0x22) // "
        for byte in string.utf8 {
            switch byte {
            case 0x22: bytes.append(0x5C); bytes.append(0x22) // \"
            case 0x5C: bytes.append(0x5C); bytes.append(0x5C) // \\
            case 0x2F: bytes.append(0x5C); bytes.append(0x2F) // \/
            case 0x08: bytes.append(0x5C); bytes.append(0x62) // \b
            case 0x09: bytes.append(0x5C); bytes.append(0x74) // \t
            case 0x0A: bytes.append(0x5C); bytes.append(0x6E) // \n
            case 0x0C: bytes.append(0x5C); bytes.append(0x66) // \f
            case 0x0D: bytes.append(0x5C); bytes.append(0x72) // \r
            case 0x00...0x1F:
                bytes.append(0x5C); bytes.append(0x75); bytes.append(0x30); bytes.append(0x30)
                bytes.append(hexDigits[Int(byte >> 4)])
                bytes.append(hexDigits[Int(byte & 0x0F)])
            default:
                bytes.append(byte)
            }
        }
        bytes.append(0x22) // "
    }

    private static func computeHash(_ canonicalJSON: String) -> Int {
        var hasher = Hasher()
        hasher.combine(canonicalJSON)
        return hasher.finalize()
    }
}

/// Unprivileged `sysctl` wrappers shared by model, collectors and UI (no subprocess).
public enum Sysctl {
    public static func value<T>(_ name: String, as _: T.Type = T.self) -> T? {
        let expectedSize = MemoryLayout<T>.size
        guard expectedSize > 0 else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: expectedSize, alignment: MemoryLayout<T>.alignment)
        defer { raw.deallocate() }
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: expectedSize)
        var size = expectedSize
        guard sysctlbyname(name, raw, &size, nil, 0) == 0, size == expectedSize else { return nil }
        return raw.load(as: T.self)
    }

    public static func string(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static let cachedModelIdentifier: String? = string("hw.model")
    public static func modelIdentifier() -> String? { cachedModelIdentifier }
}

/// Whether this machine's Apple Silicon parsers (IOReport, DVFS, SMC) can be trusted; unsupported
/// hosts stay in safe mode rather than producing fake readings.
public enum MachineSupport: Sendable, Equatable {
    case appleSilicon, intel(machine: String), unknown(machine: String)

    public static func classify(optionalARM64: Int32?, machine: String?) -> MachineSupport {
        if optionalARM64 == 1 { return .appleSilicon }
        if let machine, machine.hasPrefix("x86_64") || machine.hasPrefix("i386") { return .intel(machine: machine) }
        return .unknown(machine: machine ?? "")
    }

    public static func current() -> MachineSupport { classify(optionalARM64: Sysctl.value("hw.optional.arm64"), machine: Sysctl.string("hw.machine")) }
    public var isSupported: Bool { self == .appleSilicon }

    public var reasonKey: LocalizationKey? {
        switch self { case .appleSilicon: nil case .intel: "state.safeMode.intel" case .unknown: "state.safeMode.unknown" }
    }
    public var machineName: String {
        switch self { case .appleSilicon: "" case .intel(let machine), .unknown(let machine): machine }
    }
}

/// The local machine's identity, read without privilege via `sysctl`.
public struct MachineIdentity: Hashable, Sendable {
    public var hostName: String, cpuModel: String, osVersion: String, architecture: String

    /// `host · cpu · os (arch)` — the "This Mac" line shown on the diagnostics page.
    public var summary: String { "\(hostName) · \(cpuModel) · \(osVersion) (\(architecture))" }

    public static func current() -> MachineIdentity {
        let process = ProcessInfo.processInfo
        return MachineIdentity(
            hostName: process.hostName, cpuModel: Sysctl.string("machdep.cpu.brand_string") ?? "—",
            osVersion: process.operatingSystemVersionString, architecture: Sysctl.string("hw.machine") ?? "—"
        )
    }
}

/// Which cluster a CPU core belongs to.
public enum CoreCluster: String, Sendable, Equatable, CaseIterable, Codable {
    case efficiency = "E", performance = "P"
}

/// Mean utilization of each core cluster from per-core readings and device-tree topology.
public enum CoreClusterAverages {
    public static func of(perCore: [Double], clusters: [CoreCluster]) -> [CoreCluster: Double]? {
        guard !perCore.isEmpty, perCore.count == clusters.count else { return nil }
        var sums: [CoreCluster: (total: Double, count: Int)] = [:]
        for (value, cluster) in zip(perCore, clusters) {
            let entry = sums[cluster] ?? (0, 0)
            sums[cluster] = (entry.total + value, entry.count + 1)
        }
        return sums.mapValues { $0.total / Double($0.count) }
    }
}

// MARK: - Defaulted Codable

public protocol DefaultValueProvider {
    associatedtype Value: Codable & Hashable & Sendable
    static var defaultValue: Value { get }
    static func decode(from decoder: Decoder) throws -> Value
}

public extension DefaultValueProvider {
    static func decode(from decoder: Decoder) throws -> Value { try decoder.singleValueContainer().decode(Value.self) }
}

public protocol DefaultCodableValue { static var defaultValue: Self { get } }
public protocol ClampedIntDefaultProvider: DefaultValueProvider where Value == Int { static var validRange: ClosedRange<Int> { get } }

public extension ClampedIntDefaultProvider {
    static func clamp(_ value: Int) -> Int { min(validRange.upperBound, max(validRange.lowerBound, value)) }
    static func decode(from decoder: Decoder) throws -> Int { clamp(try decoder.singleValueContainer().decode(Int.self)) }
}

public enum TypeDefault<Value: DefaultCodableValue & Codable & Hashable & Sendable>: DefaultValueProvider {
    public static var defaultValue: Value { Value.defaultValue }
}

public enum FallbackDefault<Value: DefaultCodableValue & Codable & Hashable & Sendable>: DefaultValueProvider {
    public static var defaultValue: Value { Value.defaultValue }
    public static func decode(from decoder: Decoder) throws -> Value { (try? decoder.singleValueContainer().decode(Value.self)) ?? Value.defaultValue }
}

public enum TrueDefault: DefaultValueProvider { public static let defaultValue = true }

extension Bool: DefaultCodableValue { public static let defaultValue = false }
extension Int: DefaultCodableValue { public static let defaultValue = 0 }
extension Array: DefaultCodableValue { public static var defaultValue: Self { [] } }
extension Set: DefaultCodableValue { public static var defaultValue: Self { [] } }

@propertyWrapper
public struct DefaultCodable<Provider: DefaultValueProvider>: Hashable, Sendable, Codable {
    public var wrappedValue: Provider.Value
    public init(wrappedValue: Provider.Value = Provider.defaultValue) { self.wrappedValue = wrappedValue }
    public init(from decoder: Decoder) throws { self.wrappedValue = try Provider.decode(from: decoder) }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

public extension KeyedDecodingContainer {
    func decode<P: DefaultValueProvider>(_ type: DefaultCodable<P>.Type, forKey key: Key) throws -> DefaultCodable<P> {
        try decodeIfPresent(type, forKey: key) ?? DefaultCodable(wrappedValue: P.defaultValue)
    }
}

public typealias Defaulted<Value: DefaultCodableValue & Codable & Hashable & Sendable> = DefaultCodable<TypeDefault<Value>>
public typealias LenientDefaulted<Value: DefaultCodableValue & Codable & Hashable & Sendable> = DefaultCodable<FallbackDefault<Value>>
public typealias DefaultFalse = Defaulted<Bool>
public typealias DefaultTrue = DefaultCodable<TrueDefault>
public typealias DefaultEmptyArray<Element: Codable & Hashable & Sendable> = Defaulted<[Element]>
public typealias DefaultEmptySet<Element: Codable & Hashable & Sendable> = Defaulted<Set<Element>>

extension Aggregation: DefaultCodableValue { public static let defaultValue = Self.single }
extension HistoryWindow: DefaultCodableValue { public static let defaultValue = Self.hour }
extension TemperatureUnit: DefaultCodableValue { public static let defaultValue = Self.auto }
extension SpaceUnit: DefaultCodableValue { public static let defaultValue = Self.auto }
extension BandwidthFormat: DefaultCodableValue { public static let defaultValue = Self.kilobytes }
extension NetworkRateDecimals: DefaultCodableValue { public static let defaultValue = Self.automatic }
extension NetworkUnitSize: DefaultCodableValue { public static let defaultValue = Self.automatic }
extension ActivityThreshold: DefaultCodableValue { public static let defaultValue = Self.automatic }
extension CPUGraphBreakdown: DefaultCodableValue { public static let defaultValue = Self.automatic }
extension MemoryGraphDisplay: DefaultCodableValue { public static let defaultValue = Self.automatic }
extension GPUGraphDisplay: DefaultCodableValue { public static let defaultValue = Self.automatic }
extension NetworkMenuBarOptions: DefaultCodableValue { public static let defaultValue = Self.default }
extension RingDetail.Style: DefaultCodableValue { public static let defaultValue = Self.gigahertz }
extension RingLeaf.Size: DefaultCodableValue { public static let defaultValue = Self.small }
extension RingLeaf.Value: DefaultCodableValue { public static let defaultValue = Self.metric }
extension HeaderReading.Value: DefaultCodableValue { public static let defaultValue = Self.metric }
extension HeaderLeaf.Kind: DefaultCodableValue { public static let defaultValue = Self.detail }
