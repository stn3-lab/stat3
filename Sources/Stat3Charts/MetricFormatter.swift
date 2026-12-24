import Foundation
import os
import Stat3Model

public struct MetricFormatter: Sendable {
    public static let missing = "\u{2014}", shared = MetricFormatter()

    /// Formats Page Ins / Page Outs as page count through the byte formatter
    /// (count ÷ 1024, minimum unit KB).
    public static func pageDelta(_ pages: Double) -> String {
        guard pages.isFinite, pages >= 0 else { return missing }
        let kb = pages == 0 ? 0 : pages / 1024
        if kb >= 1_048_576 { return shared.number(kb / 1_048_576, fractionDigits: 1) + " GB" }
        if kb >= 1024 { return shared.number(kb / 1024, fractionDigits: 0) + " MB" }
        return shared.number(kb, fractionDigits: 0) + " KB"
    }

    /// Boot timestamp as medium date + short time in the UI language, or `—` when missing.
    public static func poweredOn(_ date: Date?) -> String {
        date.map { value in defaults.withLockUnchecked { $0.formatPoweredOn(value) } } ?? missing
    }

    private struct DefaultsState {
        private static let maxCachedFormatters = 32
        var units = DisplayUnits(), locale = Locale.current
        private var cache: [String: Formatter] = [:]

        private mutating func formatter<T: Formatter>(key: String, make: () -> T) -> T {
            if let existing = cache[key] as? T { return existing }
            if cache.count >= Self.maxCachedFormatters { cache.removeAll(keepingCapacity: true) }
            let created = make()
            cache[key] = created
            return created
        }

        mutating func formatPoweredOn(_ date: Date) -> String {
            let current = locale
            return formatter(key: "date|\(current.identifier)") { () -> DateFormatter in
                let f = DateFormatter()
                (f.locale, f.timeZone, f.dateStyle, f.timeStyle) = (current, .autoupdatingCurrent, .medium, .short)
                return f
            }.string(from: date)
        }
        mutating func formatDuration(_ seconds: Double, locale: Locale) -> String? {
            let subMinute = seconds < 60
            return formatter(key: "dur|\(locale.identifier)|\(subMinute)") { () -> DateComponentsFormatter in
                let f = DateComponentsFormatter()
                var calendar = Calendar(identifier: .gregorian)
                calendar.locale = locale
                (f.calendar, f.unitsStyle, f.zeroFormattingBehavior, f.allowedUnits, f.maximumUnitCount) =
                    (calendar, .full, .dropAll, subMinute ? [.second] : [.day, .hour, .minute], subMinute ? 1 : 2)
                return f
            }.string(from: seconds)
        }
    }

    private static let defaults = OSAllocatedUnfairLock(uncheckedState: DefaultsState())

    /// App-wide display-unit policy; tests override via `init(units:)`.
    public static var currentUnits: DisplayUnits {
        get { defaults.withLockUnchecked { $0.units } }
        set { defaults.withLockUnchecked { $0.units = newValue } }
    }

    /// UI language locale; durations and grouping follow this rather than the system locale.
    public static var currentLocale: Locale {
        get { defaults.withLockUnchecked { $0.locale } }
        set { defaults.withLockUnchecked { $0.locale = newValue } }
    }

    private let localeOverride: Locale?, unitsOverride: DisplayUnits?, regionOverride: Locale?

    public var locale: Locale { localeOverride ?? Self.currentLocale }
    public var units: DisplayUnits { unitsOverride ?? Self.currentUnits }
    /// Region deciding `auto` units, separate from the UI locale.
    public var region: Locale { regionOverride ?? .current }

    public init(locale: Locale? = nil, units: DisplayUnits? = nil, region: Locale? = nil) {
        (self.localeOverride, self.unitsOverride, self.regionOverride) = (locale, units, region)
    }

    public func string(value: Double, format: MetricFormat) -> String {
        guard value.isFinite else { return Self.missing }
        return switch format {
        case .number(let digits): number(value, fractionDigits: digits)
        case .percent(let digits): number(value, fractionDigits: digits) + "%"
        case .ratio(let digits): (value * 100).isFinite ? number(value * 100, fractionDigits: digits) + "%" : Self.missing
        case .bytes: bytes(value)
        case .bytesPerSecond: rate(value, decimals: .automatic, units: .automatic)
        case .duration: duration(value)
        case .temperature: temperature(value)
        case .power: power(value)
        case .frequency: frequency(value)
        }
    }

    private func power(_ value: Double) -> String {
        if value == 0 { return "0 W" }
        return abs(value) < 1 ? "\(number(value * 1_000, fractionDigits: 0)) mW" : "\(number(value, fractionDigits: 1)) W"
    }

    private func number(_ value: Double, fractionDigits: Int) -> String {
        let digits = max(0, fractionDigits)
        return formatted(value, minimumFractionDigits: digits, maximumFractionDigits: digits)
    }
    private func formatted(_ value: Double, minimumFractionDigits: Int, maximumFractionDigits: Int) -> String {
        let minDigits = max(0, minimumFractionDigits), maxDigits = max(minDigits, maximumFractionDigits)
        let currentLocale = locale, useGrouping = abs(value) >= 1_000
        // `en_US_POSIX` suppresses grouping under `.automatic`; use `en_US` when grouping is requested.
        let formattingLocale = useGrouping && currentLocale.identifier == "en_US_POSIX" ? Locale(identifier: "en_US") : currentLocale
        let style = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(minDigits...maxDigits)).grouping(useGrouping ? .automatic : .never).locale(formattingLocale)
        if value == 0 { return 0.0.formatted(style) }
        if value < 0, value >= -0.5 {
            let zeroText = 0.0.formatted(style)
            if abs(value).formatted(style) == zeroText { return zeroText }
        }
        return value.formatted(style)
    }

    private static let decimalByteUnits: [(scale: Double, suffix: String)] = [(1e15, "PB"), (1e12, "TB"), (1e9, "GB"), (1e6, "MB"), (1e3, "KB")]
    private func formatAutoBytes(_ value: Double, includePetabytes: Bool = false, formatScaled: (Double) -> String) -> String {
        let table = includePetabytes ? Self.decimalByteUnits[...] : Self.decimalByteUnits.dropFirst()
        return table.first { value >= $0.scale }.map { "\(formatScaled(value / $0.scale)) \($0.suffix)" } ?? "\(number(value, fractionDigits: 0)) B"
    }

    private func spaceString(_ value: Double, formatScaled: (Double) -> String) -> String {
        switch units.space {
        case .gigabytes: "\(number(value / 1e9, fractionDigits: 2)) GB"
        case .megabytes: "\(number(value / 1e6, fractionDigits: 0)) MB"
        case .auto: formatAutoBytes(value, formatScaled: formatScaled)
        }
    }

    /// Three significant digits with a space (`48.2 GB`), matching volume rows.
    private func bytes(_ value: Double) -> String {
        guard value >= 0 else { return Self.missing }
        return spaceString(value) { number($0, fractionDigits: $0 >= 100 ? 0 : ($0 >= 10 ? 1 : 2)) }
    }

    /// Volume detail ring legend: at most one decimal, trailing `.0` dropped (`417.2 GB`, `210 GB`).
    public func volumeSpace(_ bytes: UInt64) -> String {
        spaceString(Double(bytes)) { formatted($0, minimumFractionDigits: 0, maximumFractionDigits: 1) }
    }

    /// Cumulative decimal bytes with two decimals (`898.45 GB`, `1.53 TB`), or `—` when unreadable.
    public static func decimalBytes(_ bytes: UInt64?) -> String {
        bytes.map { shared.formatAutoBytes(Double($0), includePetabytes: true) { shared.number($0, fractionDigits: 2) } } ?? missing
    }

    /// Menu-bar rate honoring per-element `decimals` and `units` overrides.
    public func rate(_ value: Double, decimals: NetworkRateDecimals, units menuUnits: NetworkUnitSize) -> String {
        let isBits = units.bandwidth == .kilobits || units.bandwidth == .megabits
        let amount = isBits ? value * 8 : value
        guard value.isFinite, value >= 0, amount.isFinite else { return Self.missing }
        let unit = isBits ? "b" : "B"
        let (scaled, prefix, autoDigits): (Double, String, Int) = switch units.bandwidth {
        case .megabytes, .megabits: (amount / 1e6, "M", 1)
        case .kilobytes, .kilobits, .automatic:
            if amount >= 1e9 { (amount / 1e9, "G", 1) }
            else if amount >= 1e6 { (amount / 1e6, "M", 1) }
            else if units.bandwidth == .automatic, amount >= 1, amount < 1e3 { (amount, "", 0) }
            else { (amount / 1e3, "K", 0) }
        }
        guard scaled.isFinite else { return Self.missing }
        let label = switch menuUnits {
        case .automatic, .fullRate: "\(prefix)\(unit)/s"
        case .magnitudeAndUnit: "\(prefix)\(unit)"
        case .magnitude: prefix.isEmpty ? unit : prefix
        }
        return "\(number(scaled, fractionDigits: decimals.digits ?? autoDigits)) \(label)"
    }

    /// Largest finite duration accepted before `DateComponentsFormatter` overflows (~31,700 years).
    private static let maxDurationSeconds: Double = 1e12

    private func duration(_ value: Double) -> String {
        guard value <= Self.maxDurationSeconds else { return Self.missing }
        let clamped = value > 0 ? value : 0
        if clamped > 0, clamped < 1 {
            let ms = clamped * 1_000
            if ms < 0.1 { return "< \(number(0.1, fractionDigits: 1)) ms" }
            if ms < 0.95 { return "\(number(ms, fractionDigits: 1)) ms" }
            let roundedMs = ms.rounded()
            if roundedMs < 1_000 { return "\(number(roundedMs, fractionDigits: 0)) ms" }
        }
        let roundedSeconds = clamped.rounded(), currentLocale = locale
        return Self.defaults.withLockUnchecked { $0.formatDuration(roundedSeconds, locale: currentLocale) }
            ?? "\(number(roundedSeconds, fractionDigits: 0))s"
    }

    private func temperature(_ celsius: Double) -> String {
        let unit = TemperatureUnit.resolved(units.temperature, locale: region)
        let converted = unit.convert(celsius: celsius)
        return converted.isFinite ? number(converted, fractionDigits: 0) + unit.symbol : Self.missing
    }

    /// Frequency always formatted in GHz with two decimals (`3.15 GHz`), or `—` when non-finite.
    public func gigahertz(_ hertz: Double) -> String {
        hertz.isFinite ? "\(number(hertz / 1e9, fractionDigits: 2)) GHz" : Self.missing
    }

    private func frequency(_ value: Double) -> String {
        abs(value) < 1e8 ? "\(number(value / 1e6, fractionDigits: 1)) MHz" : gigahertz(value)
    }
}
