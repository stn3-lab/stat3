import Foundation
import Stat3Model

public struct ChartPoint: Hashable, Sendable {
    public let timestamp: Date, value: Double
    public init(timestamp: Date, value: Double) { (self.timestamp, self.value) = (timestamp, value) }
}

public struct ChartSeries: Hashable, Sendable {
    public let key: SeriesKey, display: MetricDisplay, points: [ChartPoint]
    public let latest: ChartPoint?, freshness: Freshness, expectedInterval: TimeInterval?

    public init(key: SeriesKey, display: MetricDisplay, points: [ChartPoint], latest: ChartPoint?, freshness: Freshness, expectedInterval: TimeInterval?) {
        (self.key, self.display, self.points, self.latest, self.freshness, self.expectedInterval) = (key, display, points, latest, freshness, expectedInterval)
    }

    /// Whether the newest reading can be drawn (including aged readings; only stale/missing are withheld).
    public var isAvailable: Bool { latest != nil && freshness.isAvailable }
}

public struct ChartReading: Hashable, Sendable {
    public let series: [ChartSeries]
    public init(series: [ChartSeries] = []) { self.series = series }
    public var primary: ChartSeries? { series.first }
    public var primaryValue: Double? { primary?.latest?.value }
    public var isAvailable: Bool { primary?.isAvailable ?? false }
    public var isEmpty: Bool { series.isEmpty }
}

/// Shared scale arithmetic for readouts without a natural ceiling.
public enum ChartScale {
    /// Smallest of 1 / 2 / 5 × 10ⁿ that is at least `peak`.
    public static func niceCeiling(_ peak: Double) -> Double {
        guard peak.isFinite, peak > 0 else { return 1 }
        let magnitude = pow(10, log10(peak).rounded(.down))
        guard magnitude.isFinite, magnitude > 0 else { return peak }
        for step in [1.0, 2.0, 5.0, 10.0] {
            let candidate = step * magnitude
            if !candidate.isFinite || peak <= candidate { return candidate.isFinite ? candidate : peak }
        }
        return peak
    }
}

/// Shared 2 GHz ring scale for Apple Silicon GPU frequency.
public enum GPUFrequencyScale {
    public static let fullScaleHertz: Double = 2_000_000_000
    public static func fraction(_ hertz: Double) -> Double { hertz.isFinite && hertz > 0 ? min(1, hertz / fullScaleHertz) : 0 }
    public static func text(_ hertz: Double) -> String { MetricFormatter.shared.string(value: hertz, format: .frequency) }
}

/// One scale for every circular reading: fixed hardware ceilings where known, else window peak.
public enum RingScale {
    public static let temperatureCeilingCelsius = 105.0, temperatureCeilingFahrenheit = 221.0
    public static let fanCeilingRPM = 4_000.0, powerCeilingWatts = 60.0, frequencyCeilingHertz = 4_500_000_000.0
    public static let rateFloorBytesPerSecond = 1_048_576.0, bytesFloor = 1_073_741_824.0, countFloor = 100.0

    public static func fraction(for series: ChartSeries, descriptor: MetricDescriptor? = nil) -> Double? {
        guard series.isAvailable, let value = series.latest?.value, value.isFinite else { return nil }
        let unit = descriptor?.unit ?? BuiltinMetrics.metric(for: series.key.metric.name)?.template.unit
        let peak = max(series.points.lazy.map(\.value).filter(\.isFinite).max() ?? 0, value)
        let denom: Double = switch (series.display.format, unit, descriptor?.semantics) {
        case (.percent, _, _), (.number, .percent, _): 100
        case (.ratio, _, _), (.number, _, .utilization), (.number, _, .pressure), (.number, _, .ratio): 1
        case (.temperature, _, _), (.number, .fahrenheit, _), (.number, .celsius, _), (.number, _, .temperature):
            unit == .fahrenheit ? temperatureCeilingFahrenheit : temperatureCeilingCelsius
        case (.power, _, _), (.number, .watt, _), (.number, _, .power): max(peak, powerCeilingWatts)
        case (.frequency, _, _), (.number, .hertz, _), (.number, _, .frequency): max(peak, frequencyCeilingHertz)
        case (.bytesPerSecond, _, _), (.number, .bytesPerSecond, _): max(rateFloorBytesPerSecond, ChartScale.niceCeiling(peak))
        case (.bytes, _, _), (.number, .bytes, _), (.number, _, .memory): max(bytesFloor, ChartScale.niceCeiling(peak))
        case (.duration, _, _), (.number, .second, _), (.number, _, .duration): max(1, ChartScale.niceCeiling(peak))
        case (.number, _, _): unit?.ucum.contains("rpm") == true ? max(peak, fanCeilingRPM) : max(countFloor, ChartScale.niceCeiling(peak))
        }
        return denom.isFinite && denom > 0 ? min(1, max(0, value / denom)) : nil
    }
}

/// 90th-percentile column-chart scale over 120 sampling buckets, raised to a round step.
/// Stateless and computed from drawn column means so heavy-tailed bursts clip cleanly with a 1pt cap.
public enum BarScale {
    public static let buckets = 120, fallbackCadence: TimeInterval = 2

    public static func cadence(_ points: [ChartPoint]) -> TimeInterval { BarColumns.observedCadence([points]) ?? fallbackCadence }
    public static func stacked(_ series: [ChartSeries], window: TimeInterval? = nil) -> Double { stacked(series.map(\.points), window: window) }
    public static func stacked(_ points: [[ChartPoint]], window: TimeInterval? = nil) -> Double {
        let resolvedWindow = window ?? cadence(points.first { !$0.isEmpty } ?? []) * Double(buckets)
        guard let layout = bucketed(points, window: resolvedWindow) else { return 1 }
        return p90Ceiling(filledColumnSums(in: layout, seriesCount: points.count))
    }
    public static func pair(up: ChartSeries, down: ChartSeries, window: TimeInterval? = nil) -> (up: Double, down: Double, combined: Double) {
        pair(up: up.points, down: down.points, window: window)
    }
    public static func pair(up: [ChartPoint], down: [ChartPoint], window: TimeInterval? = nil) -> (up: Double, down: Double, combined: Double) {
        let nonEmpty = [up, down].filter { !$0.isEmpty }
        let resolvedWindow = window ?? (nonEmpty.map(cadence).min() ?? fallbackCadence) * Double(buckets)
        guard !nonEmpty.isEmpty, let layout = bucketed([up, down], window: resolvedWindow) else { return (1, 1, 1) }
        let (upValues, downValues) = (layout.values[0].compactMap { $0 }, layout.values[1].compactMap { $0 })
        guard !upValues.isEmpty || !downValues.isEmpty else { return (1, 1, 1) }
        let (upScale, downScale) = (p90Ceiling(upValues), p90Ceiling(downValues))
        let combined = (upValues.isEmpty || downValues.isEmpty) ? (upValues.isEmpty ? downScale : upScale)
            : max(upScale, downScale, p90Ceiling(upValues + downValues + filledColumnSums(in: layout, seriesCount: 2)))
        return (upScale, downScale, combined)
    }
    /// Formats with a known denominator (`ratio` -> 1, `percent` -> 100); others scale from data.
    public static func fixedScale(for format: MetricFormat) -> Double? {
        switch format {
        case .ratio: 1
        case .percent: 100
        default: nil
        }
    }
    public static func percentile(_ values: [Double], _ fraction: Double) -> Double {
        let sorted = values.filter(\.isFinite).sorted()
        guard !sorted.isEmpty else { return 1 }
        let clamped = fraction.isNaN ? 0 : min(1, max(0, fraction))
        return sorted[min(sorted.count - 1, max(0, Int(Double(sorted.count) * clamped)))]
    }
    private static func p90Ceiling(_ values: [Double]) -> Double { values.isEmpty ? 1 : ChartScale.niceCeiling(percentile(values, 0.9)) }
    private static func filledColumnSums(in layout: BarColumns, seriesCount: Int) -> [Double] {
        (0..<layout.columns).compactMap { col in
            guard layout.isFilled(col) else { return nil }
            return (0..<seriesCount).reduce(0.0) { acc, s in
                guard let v = layout.value(s, at: col), v.isFinite else { return acc }
                let sum = acc + v
                return sum.isFinite ? sum : .greatestFiniteMagnitude
            }
        }
    }
    private static func bucketed(_ points: [[ChartPoint]], window: TimeInterval) -> BarColumns? {
        let span = window.isFinite ? max(1, window) : max(1, fallbackCadence * Double(buckets)), bucket = max(0.001, span / Double(buckets))
        guard let newest = points.compactMap({ $0.map(\.timestamp).max() }).max(), BarColumns.bucketIndex(newest, bucket: bucket) != nil else { return nil }
        return BarColumns.make(points: points, columns: buckets, cadence: bucket, clampNonNegative: true)
    }
}

/// Off-scale columns give up 2pt (1pt gap + 1pt cap) so clipping is visually distinct from a peak.
public enum BarCap {
    public static let inset: CGFloat = 2, thickness: CGFloat = 1

    public static func isClipped(value: Double, scale: Double) -> Bool { value.isFinite && scale.isFinite && scale > 0 && value > max(0.0001, scale) }
    static func clampedFraction(value: Double, scale: Double) -> CGFloat {
        let ratio = value / max(0.0001, scale)
        return CGFloat(ratio.isFinite ? max(0, min(1, ratio)) : 1)
    }
    public static func bodyHeight(span: CGFloat, value: Double, scale: Double) -> CGFloat {
        guard span.isFinite, span > 0, value.isFinite, value > 0, scale.isFinite, scale > 0 else { return 0 }
        return isClipped(value: value, scale: scale) ? max(0, span - inset) : span * clampedFraction(value: value, scale: scale)
    }
}

/// Wall-clock time bucketing for column and line charts. The newest sample anchors the rightmost
/// column. Empty columns stay `nil` so gaps are never bridged or filled with fake zeros.
public struct BarColumns: Hashable, Sendable {
    public let columns: Int, bucket: TimeInterval, values: [[Double?]], counts: [[Int]]
    public static let fallbackCadence: TimeInterval = 2, maxColumns = 2_048

    public func isFilled(series: Int, at column: Int) -> Bool { counts.indices.contains(series) && counts[series].indices.contains(column) && counts[series][column] > 0 }
    public func isFilled(_ column: Int) -> Bool { counts.indices.contains { isFilled(series: $0, at: column) } }
    public func isAllFilled(_ column: Int) -> Bool { !counts.isEmpty && counts.indices.allSatisfy { isFilled(series: $0, at: column) } }
    public func runs(series: Int) -> [Range<Int>] { runs { isFilled(series: series, at: $0) } }
    public func commonRuns() -> [Range<Int>] { runs { isAllFilled($0) } }
    public func value(_ series: Int, at column: Int) -> Double? { values.indices.contains(series) && values[series].indices.contains(column) ? values[series][column] : nil }
    public func peak() -> Double { values.lazy.joined().compactMap { $0 }.filter(\.isFinite).max() ?? 0 }

    private func runs(where predicate: (Int) -> Bool) -> [Range<Int>] {
        var result: [Range<Int>] = [], start: Int?
        for column in 0..<columns {
            if predicate(column) { start = start ?? column }
            else if let first = start {
                result.append(first..<column)
                start = nil
            }
        }
        if let first = start { result.append(first..<columns) }
        return result
    }

    /// Largest stacked total among columns where every series is filled.
    public func stackedPeak() -> Double {
        (0..<columns).lazy.filter(isAllFilled).reduce(0.0) { best, col in
            let total = values.indices.reduce(0.0) { acc, s in
                guard let v = values[s][col], v.isFinite else { return acc }
                let sum = acc + max(0, v)
                return sum.isFinite ? sum : .greatestFiniteMagnitude
            }
            return total.isFinite ? max(best, total) : best
        }
    }

    private static func validCadence(_ value: TimeInterval?) -> TimeInterval? { value.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
    private static func resolvedBucket(cadence: TimeInterval?, points: [[ChartPoint]], fallback: TimeInterval = BarColumns.fallbackCadence) -> TimeInterval {
        max(0.001, validCadence(cadence) ?? validCadence(observedCadence(points)) ?? validCadence(fallback) ?? fallbackCadence)
    }

    /// Buckets timestamped series using the coarsest declared or observed cadence, anchoring the
    /// rightmost column to `end` when supplied or to the newest sample otherwise.
    public static func make(
        points: [[ChartPoint]], columns: Int, cadence: TimeInterval? = nil,
        fallbackCadence: TimeInterval = BarColumns.fallbackCadence, end: Date? = nil, clampNonNegative: Bool = false
    ) -> BarColumns {
        let count = max(1, columns), bucket = resolvedBucket(cadence: cadence, points: points, fallback: fallbackCadence)
        var means = [[Double]](repeating: [Double](repeating: 0, count: count), count: points.count)
        var counts = [[Int]](repeating: [Int](repeating: 0, count: count), count: points.count)
        let newestEnd = end.flatMap { $0.timeIntervalSinceReferenceDate.isFinite ? $0 : nil }
        if let newest = newestEnd ?? points.lazy.joined().map(\.timestamp).filter(\.timeIntervalSinceReferenceDate.isFinite).max() {
            let anchor = bucketIndex(newest, bucket: bucket)
            for (seriesIndex, series) in points.enumerated() {
                for point in series where point.value.isFinite {
                    guard let column = columnIndex(for: point.timestamp, newest: newest, anchor: anchor, bucket: bucket, count: count) else { continue }
                    let value = clampNonNegative ? max(0, point.value) : point.value
                    let nextCount = counts[seriesIndex][column] + 1, current = means[seriesIndex][column]
                    let delta = value - current, n = Double(nextCount)
                    let nextMean = current + (delta.isFinite ? delta / n : (value / n - current / n))
                    guard nextMean.isFinite else { continue }
                    means[seriesIndex][column] = nextMean
                    counts[seriesIndex][column] = nextCount
                }
            }
        }
        let values: [[Double?]] = points.indices.map { s in (0..<count).map { c in counts[s][c] > 0 ? means[s][c] : nil } }
        return BarColumns(columns: count, bucket: bucket, values: values, counts: counts)
    }

    /// Buckets wall-clock series across enough columns to span oldest through newest at `cadence`,
    /// preserving the rightmost `maxColumns` window when the span exceeds the cap.
    public static func timeline(points: [[ChartPoint]], cadence declared: TimeInterval? = nil, maxColumns: Int = BarColumns.maxColumns) -> BarColumns {
        let cadence = resolvedBucket(cadence: declared, points: points)
        return make(points: points, columns: max(2, spanBuckets(points: points, cadence: cadence, limit: max(2, maxColumns)) ?? 2), cadence: cadence)
    }

    /// Columns covered by `series`, capped at `maximum`.
    public static func fittingColumns(series: [ChartSeries], maximum: Int) -> Int {
        let limit = max(1, maximum), points = series.map(\.points), cadence = resolvedBucket(cadence: maxCadence(of: series), points: points)
        return spanBuckets(points: points, cadence: cadence, limit: limit).map { max(1, min(limit, $0)) } ?? limit
    }

    public static func make(series: [ChartSeries], columns: Int, end: Date? = nil) -> BarColumns {
        make(points: series.map(\.points), columns: columns, cadence: maxCadence(of: series), end: end)
    }
    public static func cadence(of series: ChartSeries) -> Cadence { Cadence.resolve(declared: series.expectedInterval, spacings: Cadence.spacings(series.points.map(\.timestamp))) }
    static func maxCadence(of series: [ChartSeries]) -> TimeInterval? { series.compactMap { validCadence(cadence(of: $0).interval) }.max() }
    static func observedCadence(_ series: [[ChartPoint]]) -> TimeInterval? { Cadence.observed(spacings: series.flatMap { Cadence.spacings($0.map(\.timestamp)) }) }

    private static func spanBuckets(points: [[ChartPoint]], cadence: TimeInterval, limit: Int) -> Int? {
        let stamps = points.flatMap { [$0.first?.timestamp, $0.last?.timestamp] }.compactMap { $0 }.filter(\.timeIntervalSinceReferenceDate.isFinite)
        guard let newest = stamps.max(), let oldest = stamps.min() else { return nil }
        let cap = max(1, limit), bucket = max(0.001, validCadence(cadence) ?? fallbackCadence)
        let raw: Double = if let hi = bucketIndex(newest, bucket: bucket), let lo = bucketIndex(oldest, bucket: bucket) { Double(hi - lo) + 1 }
        else { (newest.timeIntervalSince(oldest) / bucket).rounded() + 1 }
        return raw.isFinite ? Int(min(max(1, raw), Double(cap))) : cap
    }

    /// Nearest grid boundary so slight wake jitter never opens a one-column phantom hole.
    static func bucketIndex(_ date: Date, bucket: TimeInterval) -> Int64? {
        let scaled = (date.timeIntervalSince1970 / bucket).rounded()
        return scaled.isFinite && abs(scaled) < Double(Int64.max / 2) ? Int64(scaled) : nil
    }

    private static func columnIndex(for timestamp: Date, newest: Date, anchor: Int64?, bucket: TimeInterval, count: Int) -> Int? {
        let minDelta = Int64(1 - count), delta: Int64
        if let anchor, let index = bucketIndex(timestamp, bucket: bucket) { delta = index - anchor }
        else {
            let raw = (timestamp.timeIntervalSince(newest) / bucket).rounded()
            guard raw.isFinite, raw >= Double(minDelta), raw <= 0 else { return nil }
            delta = Int64(raw)
        }
        return delta >= minDelta && delta <= 0 ? Int(delta) + count - 1 : nil
    }
}
