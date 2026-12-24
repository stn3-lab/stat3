import Foundation

/// A UCUM unit string.
///
/// This is a boundary check, not a full UCUM implementation. It rejects empty units, whitespace and
/// characters that cannot appear in a unit expression, while allowing annotations such as
/// `{thread}`. Conversion and display formatting belong to the UI layer.
public struct MetricUnit: Hashable, Sendable, Codable, CustomStringConvertible {
    public let ucum: String

    public init(_ raw: String) throws {
        try Self.validate(raw)
        self.ucum = raw
    }

    public var description: String { ucum }

    public init(from decoder: Decoder) throws { try self.init(try decoder.singleValueContainer().decode(String.self)) }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(ucum)
    }

    // MARK: - Common units

    public static let one = MetricUnit(unchecked: "1")
    public static let percent = MetricUnit(unchecked: "%")
    public static let bytes = MetricUnit(unchecked: "By")
    public static let bytesPerSecond = MetricUnit(unchecked: "By/s")
    public static let celsius = MetricUnit(unchecked: "Cel")
    public static let fahrenheit = MetricUnit(unchecked: "[degF]")
    public static let watt = MetricUnit(unchecked: "W")
    public static let hertz = MetricUnit(unchecked: "Hz")
    public static let second = MetricUnit(unchecked: "s")
    public static let count = MetricUnit(unchecked: "{count}")
    public static let page = MetricUnit(unchecked: "{page}")
    public static let rpm = MetricUnit(unchecked: "{rpm}")
    public static let ratio = MetricUnit(unchecked: "1")

    // MARK: - Validation

    private static let allowed: Set<Character> = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789%./*^+-[]_'\""
    )

    private static func validate(_ raw: String) throws {
        guard !raw.isEmpty else { throw MetricUnitError.empty }
        var annotationLength: Int?
        for character in raw {
            if character.isWhitespace { throw MetricUnitError.whitespace }
            if let length = annotationLength {
                if character == "}" {
                    guard length > 0 else { throw MetricUnitError.emptyAnnotation }
                    annotationLength = nil
                } else { annotationLength = length + 1 }
            } else if character == "{" { annotationLength = 0 }
            else if character == "}" { throw MetricUnitError.unbalancedBraces }
            else if !allowed.contains(character) { throw MetricUnitError.invalidCharacter(character) }
        }
        if annotationLength != nil { throw MetricUnitError.unbalancedBraces }
    }

    private init(unchecked: String) { self.ucum = unchecked }
}

public enum MetricUnitError: Error, Equatable, Sendable, CustomStringConvertible {
    case empty, whitespace, invalidCharacter(Character), emptyAnnotation, unbalancedBraces

    public var description: String {
        switch self {
        case .empty: "a metric unit cannot be empty"
        case .whitespace: "a metric unit cannot contain whitespace"
        case .invalidCharacter(let character): "invalid character in a metric unit: \(character)"
        case .emptyAnnotation: "a unit annotation cannot be empty"
        case .unbalancedBraces: "unbalanced annotation braces in a metric unit"
        }
    }
}

/// Display unit for temperatures; `auto` follows the locale (Fahrenheit in the US, Celsius elsewhere).
public enum TemperatureUnit: String, CaseIterable, Codable, Sendable, PrefixedTitleKey {
    case auto, celsius, fahrenheit, kelvin

    public static let titleKeyPrefix = "settings.units.temperature"
    public var symbol: String { self == .kelvin ? "K" : "°" }

    public static func resolved(_ unit: TemperatureUnit, locale: Locale = .current) -> TemperatureUnit {
        unit == .auto ? (locale.measurementSystem == .us ? .fahrenheit : .celsius) : unit
    }

    public func convert(celsius: Double) -> Double {
        switch Self.resolved(self) {
        case .fahrenheit: celsius * 9 / 5 + 32
        case .kelvin: celsius + 273.15
        case .celsius, .auto: celsius
        }
    }
}

public enum SpaceUnit: String, CaseIterable, Codable, Sendable, PrefixedTitleKey {
    case auto, megabytes, gigabytes
    public static let titleKeyPrefix = "settings.units.space"
}

public enum BandwidthFormat: String, CaseIterable, Codable, Sendable, PrefixedTitleKey {
    case kilobytes, megabytes, kilobits, megabits, automatic
    public static let titleKeyPrefix = "settings.units.bandwidth"
}

/// Formatter-side display-unit policy passed into the chart layer without importing UI settings.
public struct DisplayUnits: Hashable, Codable, Sendable {
    @Defaulted public var temperature: TemperatureUnit
    @Defaulted public var space: SpaceUnit
    @Defaulted public var bandwidth: BandwidthFormat

    public init(
        temperature: TemperatureUnit = .auto, space: SpaceUnit = .auto, bandwidth: BandwidthFormat = .kilobytes
    ) {
        (self.temperature, self.space, self.bandwidth) = (temperature, space, bandwidth)
    }
}

// MARK: - Display & Localization

/// A stable lower-case dot-separated key into a localized string table (e.g. `metric.cpu.utilization.title`).
public struct LocalizationKey: StringIdentifier {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public var isValid: Bool {
        guard !rawValue.isEmpty, rawValue.count <= 200 else { return false }
        let segments = rawValue.split(separator: ".", omittingEmptySubsequences: false)
        return !segments.isEmpty && segments.allSatisfy { segment in
            guard let first = segment.first, first.isASCII, first.isLowercase, first.isLetter else { return false }
            return segment.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "_" || $0 == "-") }
        }
    }
}

/// String-backed enums whose localization key follows `"\(titleKeyPrefix).\(rawValue)"`.
public protocol PrefixedTitleKey: RawRepresentable where RawValue == String {
    static var titleKeyPrefix: String { get }
}

public extension PrefixedTitleKey {
    var titleKey: LocalizationKey {
        LocalizationKey(rawValue: "\(Self.titleKeyPrefix).\(rawValue)")
    }
}

/// Text shown in the UI: built-in localization keys or external literals.
public enum DisplayText: Hashable, Sendable, Codable {
    case localized(LocalizationKey)
    /// A localized template with one integer, e.g. `Fan %d`.
    case counted(LocalizationKey, Int)
    case literal(String)

    public var isValid: Bool {
        switch self {
        case .localized(let key): key.isValid
        case .counted(let key, let count): key.isValid && count > 0
        case .literal(let text): !text.isBlank
        }
    }

    private enum CodingKeys: String, CodingKey { case localized, counted, literal }
    private struct Counted: Codable { let key: LocalizationKey, count: Int }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let key = try c.decodeIfPresent(LocalizationKey.self, forKey: .localized) { self = .localized(key) }
        else if let counted = try c.decodeIfPresent(Counted.self, forKey: .counted) { self = .counted(counted.key, counted.count) }
        else if let text = try c.decodeIfPresent(String.self, forKey: .literal) { self = .literal(text) }
        else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath, debugDescription: "DisplayText needs either a localized key or a literal"
            ))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .localized(let key): try c.encode(key, forKey: .localized)
        case .counted(let key, let count): try c.encode(Counted(key: key, count: count), forKey: .counted)
        case .literal(let text): try c.encode(text, forKey: .literal)
        }
    }
}

/// The four data roles a theme maps to colours. A chart asks for a role, never a colour.
public enum ColorRole: String, CaseIterable, Codable, Sendable { case primary, secondary, tertiary, accent }

/// How a reading is formatted for display — the input scale is explicit so ratio and percent cannot be confused.
public enum MetricFormat: Hashable, Sendable, Codable {
    case number(fractionDigits: Int), percent(fractionDigits: Int), ratio(fractionDigits: Int)
    case bytes, bytesPerSecond, duration, temperature, power, frequency

    public var isValid: Bool {
        switch self {
        case .number(let digits), .percent(let digits), .ratio(let digits): (0...6).contains(digits)
        case .bytes, .bytesPerSecond, .duration, .temperature, .power, .frequency: true
        }
    }

    /// What a metric gets when nobody declared a format.
    public static func defaultFor(unit: MetricUnit, semantics: MetricSemantics) -> MetricFormat {
        switch unit {
        case .percent: .percent(fractionDigits: 0)
        case .bytes: .bytes
        case .bytesPerSecond: .bytesPerSecond
        case .celsius, .fahrenheit: .temperature
        case .watt: .power
        case .hertz: .frequency
        case .second: .duration
        default: semantics == .utilization ? .ratio(fractionDigits: 0) : .number(fractionDigits: 2)
        }
    }
}

/// One entry in a multi-series legend.
public struct MetricComponent: Hashable, Sendable, Codable {
    public let key: String, title: DisplayText, role: ColorRole

    public init(key: String, title: DisplayText, role: ColorRole) {
        (self.key, self.title, self.role) = (key, title, role)
    }

    public var isValid: Bool { !key.isEmpty && title.isValid }
}

/// Display policy for a metric, separate from the OpenTelemetry descriptor.
public struct MetricDisplay: Hashable, Sendable, Codable {
    public let title: DisplayText, shortTitle: DisplayText?, groupTitle: DisplayText?
    public let format: MetricFormat, role: ColorRole, components: [MetricComponent]

    public init(
        title: DisplayText, shortTitle: DisplayText? = nil, groupTitle: DisplayText? = nil,
        format: MetricFormat, role: ColorRole, components: [MetricComponent] = []
    ) {
        (self.title, self.shortTitle, self.groupTitle, self.format, self.role, self.components) =
            (title, shortTitle, groupTitle, format, role, components)
    }

    public var isValid: Bool {
        title.isValid && (shortTitle?.isValid ?? true) && (groupTitle?.isValid ?? true)
            && format.isValid && components.allSatisfy(\.isValid)
            && Set(components.map(\.key)).count == components.count
    }
}
