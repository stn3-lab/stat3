import Foundation
import Stat3Model

struct OTLPDecodeOutcome: Sendable {
    let batch: SourceBatch, rejectedDataPoints: Int, errorMessage: String?
}

struct OTLPDataPoint {
    static let noRecordedValueFlag: UInt32 = 1 // DataPointFlags.FLAG_NO_RECORDED_VALUE_MASK
    enum NumericValue: Equatable {
        case finite(Double), nonFinite, missing
        static func from(_ double: Double) -> NumericValue { double.isFinite ? .finite(double) : .nonFinite }
    }

    var attributes: [String: String] = [:], attributeViolation: OTLPMetricsDecoder.AttributeViolation?
    var startTimeUnixNano: UInt64?, timeUnixNano: UInt64?
    var value: NumericValue = .missing, flags: UInt32 = 0
    static func hasNoRecordedValue(flags: UInt32) -> Bool { (flags & noRecordedValueFlag) != 0 }
}

/// Decodes OTLP/HTTP `ExportMetricsServiceRequest` payloads (JSON and protobuf). Gauges store levels;
/// monotonic sums store per-second rates (`MetricDescriptor.storesRate`); histograms stay unsupported.
enum OTLPMetricsDecoder {
    static let maxDataPointsPerRequest = 4_096, maxAttributesPerEntity = 64
    static let maxAttributeKeyBytes = 256, maxAttributeValueBytes = 1_024, maxAttributeTotalBytes = 8_192
    /// 2000-01-01T00:00:00Z in Unix nanoseconds; rejects epoch timestamps while preserving fixtures.
    static let minTimestampNanos: UInt64 = 946_684_800_000_000_000, maxFutureSkew: TimeInterval = 86_400

    enum AttributeViolation: Equatable {
        case tooMany, tooLarge
        var reason: String { self == .tooMany ? "too many attributes" : "attribute size limit exceeded" }
    }

    struct AttributeAccumulator {
        let rejectOnLimit: Bool
        var values: [String: String] = [:], count = 0, totalBytes = 0, violation: AttributeViolation?
        var resourceID: ResourceID { OTLPMetricsDecoder.resourceID(for: MetricAttributes(values)) }

        mutating func collect(
            next: () throws -> (key: String, value: String?), onOverflow: () throws -> Void = {}
        ) rethrows -> Bool {
            guard violation == nil && count < OTLPMetricsDecoder.maxAttributesPerEntity else {
                if rejectOnLimit, violation == nil { violation = .tooMany }
                try onOverflow()
                return false
            }
            let (key, value) = try next()
            count += 1
            let keyBytes = key.utf8.count, valueBytes = value?.utf8.count ?? 0, size = keyBytes + valueBytes
            guard keyBytes <= OTLPMetricsDecoder.maxAttributeKeyBytes,
                  valueBytes <= OTLPMetricsDecoder.maxAttributeValueBytes,
                  totalBytes + size <= OTLPMetricsDecoder.maxAttributeTotalBytes else {
                if rejectOnLimit {
                    violation = .tooLarge
                    values.removeAll()
                }
                return true
            }
            totalBytes += size
            if let value { values[key] = value }
            return true
        }
    }

    enum MetricKind { case gauge, sum(temporality: Int?, isMonotonic: Bool), unsupported }

    static func decode(_ data: Data, now: Date = Date()) throws -> SourceBatch { try decodeOutcome(data, now: now).batch }
    static func decodeProtobufOutcome(_ data: Data, now: Date = Date(), maxDepth: Int = OTLPProtobufDecoder.defaultMaxDepth) throws -> OTLPDecodeOutcome {
        try OTLPProtobufDecoder.decodeOutcome(data, now: now, maxDepth: maxDepth)
    }

    static func decodeOutcome(now: Date, _ body: (inout DecodeState) throws -> Void) rethrows -> OTLPDecodeOutcome {
        var state = DecodeState(maxTimestamp: now.addingTimeInterval(maxFutureSkew))
        try body(&state)
        let message = state.rejectedCount > 0
            ? "rejected \(state.rejectedCount) \(state.rejectedCount == 1 ? "data point" : "data points"): \(state.rejectionReasons.joined(separator: "; "))"
            : nil
        return OTLPDecodeOutcome(
            batch: SourceBatch(descriptors: Array(state.descriptors.values), samples: state.samples, unavailable: state.unavailable),
            rejectedDataPoints: state.rejectedCount, errorMessage: message
        )
    }

    static func decodeOutcome(_ data: Data, now: Date = Date()) throws -> OTLPDecodeOutcome {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        let request = try decoder.decode(OTLPExportRequest.self, from: data)
        return decodeOutcome(now: now) { state in
            for resourceMetrics in request.resourceMetrics ?? [] {
                let resource = collectAttributes(resourceMetrics.resource?.attributes ?? [], rejectOnLimit: false).resourceID
                for scopeMetrics in resourceMetrics.scopeMetrics ?? [] {
                    for metric in scopeMetrics.metrics ?? [] {
                        let (kind, points) = metric.kindAndPoints
                        if !points.isEmpty {
                            let remaining = max(0, maxDataPointsPerRequest - state.processedDataPoints)
                            let expected = state.samples.count + min(points.count, remaining)
                            if state.samples.capacity < expected { state.samples.reserveCapacity(expected) }
                        }
                        state.recordMetric(
                            resource: resource, name: metric.name, unit: metric.unit, kind: kind,
                            pointCount: { metric.dataPointCount },
                            overflowCount: { points.reduce(0) { $0 + ($1.hasNoRecordedValue ? 0 : 1) } }
                        ) { state, session in
                            for point in points {
                                state.addPoint(to: &session, onOverflow: { point.hasNoRecordedValue }, decode: { point.dataPoint })
                            }
                        }
                    }
                }
            }
        }
    }

    private static func temperatureTransform(for unit: MetricUnit) -> (unit: MetricUnit, toCelsius: (Double) -> Double) {
        if unit == .fahrenheit { return (.celsius, { ($0 - 32) * 5 / 9 }) }
        if unit.ucum == "K" { return (.celsius, { $0 - 273.15 }) }
        return (unit, { $0 })
    }

    struct MetricSession {
        let descriptor: MetricDescriptor, toCelsius: (Double) -> Double
        var addedSample = false, missingDeltaInterval = false, hitDataPointCap = false, hasAttributes = false
        var isMonotonicDelta: Bool { descriptor.instrument == .sum && descriptor.isMonotonic && descriptor.temporality == .delta }
    }

    struct DecodeState {
        let maxTimestamp: Date
        var descriptors: [MetricIdentity: MetricDescriptor] = [:], samples: [Sample] = []
        var sampledIdentities: Set<MetricIdentity> = [], unavailable: [MetricIdentity: UnavailableReason] = [:]
        var rejectedCount = 0, rejectionReasons: [String] = [], processedDataPoints = 0

        private mutating func recordRejection(_ dropped: Int, reason: String) {
            guard dropped > 0 else { return }
            rejectedCount += dropped
            if !rejectionReasons.contains(reason) { rejectionReasons.append(reason) }
        }

        private func canTrackUnavailable(_ id: MetricIdentity) -> Bool {
            unavailable[id] != nil || unavailable.count < OTLPMetricsDecoder.maxDataPointsPerRequest
        }

        mutating func recordMetric(
            resource: ResourceID, name: String?, unit rawUnit: String?, kind: MetricKind,
            pointCount: () throws -> Int, overflowCount: () throws -> Int,
            stream: (inout DecodeState, inout MetricSession) throws -> Void
        ) rethrows {
            guard let name, MetricName.isValid(name) else { return recordRejection(try pointCount(), reason: "invalid metric name") }
            let identity = MetricIdentity(source: "otlp", resource: resource, name: MetricName(rawValue: name))
            func reject(_ reason: String, unavailable unavailableReason: UnavailableReason) throws {
                if descriptors[identity] == nil, !sampledIdentities.contains(identity), canTrackUnavailable(identity) {
                    unavailable[identity] = unavailableReason
                }
                recordRejection(try pointCount(), reason: reason)
            }
            let unit: MetricUnit
            do { unit = try rawUnit.flatMap { $0.isEmpty ? nil : $0 }.map(MetricUnit.init) ?? .one }
            catch { return try reject("invalid unit", unavailable: .sourceError(String(describing: error))) }

            let instrument: Instrument, temporality: Temporality, isMonotonic: Bool
            switch kind {
            case .gauge: (instrument, temporality, isMonotonic) = (.gauge, .unspecified, false)
            case .sum(let rawTemporality, let monotonic):
                guard let temp: Temporality = rawTemporality == 1 ? .delta : (rawTemporality == 2 ? .cumulative : nil) else {
                    return try reject("missing aggregation temporality", unavailable: .sourceError("sum without a usable aggregation temporality"))
                }
                if !monotonic && temp == .delta { return try reject("unsupported non-monotonic delta sum", unavailable: .unsupported) }
                (instrument, temporality, isMonotonic) = (.sum, temp, monotonic)
            case .unsupported: return try reject("unsupported instrument", unavailable: .unsupported)
            }
            if processedDataPoints >= OTLPMetricsDecoder.maxDataPointsPerRequest {
                return recordRejection(try overflowCount(), reason: "request data point limit exceeded")
            }
            let (normalizedUnit, toCelsius) = isMonotonic ? (unit, { $0 }) : OTLPMetricsDecoder.temperatureTransform(for: unit)
            guard let descriptor = try? MetricDescriptor(
                identity: identity, instrument: instrument, temporality: temporality, isMonotonic: isMonotonic,
                unit: isMonotonic ? OTLPMetricsDecoder.perSecond(normalizedUnit) : normalizedUnit,
                shape: .scalar, semantics: isMonotonic ? .rate : OTLPMetricsDecoder.semantics(name: name, unit: normalizedUnit)
            ) else {
                return try reject("invalid metric descriptor", unavailable: .sourceError("invalid metric descriptor"))
            }
            var session = MetricSession(descriptor: descriptor, toCelsius: toCelsius)
            try stream(&self, &session)
            finishMetric(session)
        }

        mutating func addPoint(
            to session: inout MetricSession, onOverflow: () throws -> Bool, decode: () throws -> OTLPDataPoint
        ) rethrows {
            if processedDataPoints >= OTLPMetricsDecoder.maxDataPointsPerRequest {
                if try !onOverflow() {
                    session.hitDataPointCap = true
                    recordRejection(1, reason: "request data point limit exceeded")
                }
                return
            }
            let point = try decode()
            // `NO_RECORDED_VALUE` (`flags & 1`) is a valid OTLP staleness marker, not a rejected point.
            if OTLPDataPoint.hasNoRecordedValue(flags: point.flags) { return }
            processedDataPoints += 1

            func drop(_ reason: String) { recordRejection(1, reason: reason) }
            if let violation = point.attributeViolation { return drop(violation.reason) }
            if !point.attributes.isEmpty { session.hasAttributes = true }
            guard case .finite(let rawValue) = point.value else {
                return drop(point.value == .nonFinite ? "non-finite value" : "missing value")
            }
            guard let nanos = point.timeUnixNano, nanos > 0 else { return drop("missing timestamp") }
            let timestamp = OTLPMetricsDecoder.date(from: nanos)
            guard nanos >= OTLPMetricsDecoder.minTimestampNanos, timestamp <= maxTimestamp else { return drop("timestamp out of bounds") }

            let resolvedValue: Double
            if session.isMonotonicDelta {
                guard rawValue >= 0 else { return drop("negative monotonic delta value") }
                guard let startNanos = point.startTimeUnixNano, startNanos > 0, nanos > startNanos else {
                    session.missingDeltaInterval = true
                    return drop("invalid delta interval")
                }
                resolvedValue = rawValue / (Double(nanos - startNanos) / 1_000_000_000.0)
            } else {
                resolvedValue = session.toCelsius(rawValue)
            }
            guard resolvedValue.isFinite else { return drop("non-finite value") }

            let attrs = point.attributes.isEmpty ? MetricAttributes.empty : MetricAttributes(point.attributes)
            let key = SeriesKey(metric: session.descriptor.identity, attributes: attrs)
            guard let sample = try? Sample(series: key, timestamp: timestamp, value: .scalar(resolvedValue)) else {
                return drop("invalid data point")
            }
            samples.append(sample)
            if !session.addedSample {
                sampledIdentities.insert(session.descriptor.identity)
                session.addedSample = true
            }
        }

        private mutating func finishMetric(_ session: MetricSession) {
            let base = session.descriptor, id = base.identity, existing = descriptors[id]
            if session.addedSample || (existing == nil && !session.hitDataPointCap && descriptors.count < OTLPMetricsDecoder.maxDataPointsPerRequest) {
                descriptors[id] = (session.hasAttributes || existing?.shape == .multiSeries) ? (base.withShape(.multiSeries) ?? base) : base
                unavailable.removeValue(forKey: id)
            }
            if session.isMonotonicDelta && !session.addedSample && session.missingDeltaInterval
                && existing == nil && !sampledIdentities.contains(id) && canTrackUnavailable(id) {
                unavailable[id] = .sourceError("delta sum requires a positive start-to-end interval")
            }
        }
    }

    private static func perSecond(_ unit: MetricUnit) -> MetricUnit { unit.ucum.hasSuffix("/s") ? unit : ((try? MetricUnit(unit.ucum + "/s")) ?? unit) }
    private static let canonicalResourceKeys = ["service.name", "host.name", "service.instance.id"]
    private static func fnvHex(_ pairs: [(String, String)]) -> String {
        String(StableHash.fnv1a64(pairs.map { "\($0.0.utf8.count):\($0.0)=\($0.1.utf8.count):\($0.1)" }.joined(separator: "\u{1F}")), radix: 16)
    }

    /// Derives a stable `ResourceID` from canonical OTel resource attributes, disambiguating
    /// non-prefix slot subsets and lossy/non-ASCII segments with an FNV-1a digest.
    static func resourceID(for dictionary: MetricAttributes) -> ResourceID {
        guard !dictionary.isEmpty else { return "otlp" }
        let present = canonicalResourceKeys.compactMap { key -> (key: String, raw: String, sanitized: String)? in
            guard let raw = dictionary[key], !raw.isEmpty else { return nil }
            return (key, raw, sanitizeResourceSegment(raw))
        }
        guard !present.isEmpty else {
            return ResourceID(rawValue: "otlp-:" + fnvHex(dictionary.values.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }))
        }
        let readable = present.map(\.sanitized).filter { !$0.isEmpty }.joined(separator: ":")
        if zip(present, canonicalResourceKeys).allSatisfy({ $0.0.key == $0.1 }),
           present.allSatisfy({ $0.sanitized == $0.raw }), readable.count <= 123 {
            return ResourceID(rawValue: "otlp-" + readable)
        }
        let digest = fnvHex(present.map { ($0.key, $0.raw) }), suffix = "::" + digest
        var head = String(readable.prefix(max(0, 128 - 5 - suffix.count)))
        while head.last == ":" { head.removeLast() }
        return ResourceID(rawValue: head.isEmpty ? "otlp-:" + digest : "otlp-" + head + suffix)
    }

    private static func sanitizeResourceSegment(_ raw: String) -> String {
        var result = "", previousWasDash = false
        for ch in raw {
            if ch.isASCII && (ch.isLetter || ch.isNumber || "._-".contains(ch)) {
                result.append(ch)
                previousWasDash = (ch == "-")
            } else if !result.isEmpty && !previousWasDash {
                result.append("-")
                previousWasDash = true
            }
        }
        while result.last == "-" { result.removeLast() }
        return result
    }

    static func formatAttribute(_ value: Double) -> String? { value.isFinite ? String(value) : nil }

    fileprivate static func collectAttributes(_ attributes: [KeyValue], rejectOnLimit: Bool) -> AttributeAccumulator {
        var accumulator = AttributeAccumulator(rejectOnLimit: rejectOnLimit)
        if !attributes.isEmpty { accumulator.values.reserveCapacity(min(attributes.count, maxAttributesPerEntity)) }
        for attribute in attributes where !accumulator.collect(next: { (attribute.key ?? "", attribute.value?.text) }, onOverflow: {}) { break }
        return accumulator
    }

    private static func date(from nanos: UInt64) -> Date { Date(timeIntervalSince1970: Double(nanos / 1_000_000_000) + Double(nanos % 1_000_000_000) / 1_000_000_000.0) }

    private static let unitSemantics: [MetricUnit: MetricSemantics] = [
        .bytes: .memory, .bytesPerSecond: .rate, .watt: .power, .hertz: .frequency,
        .celsius: .temperature, .fahrenheit: .temperature, .second: .duration,
    ]
    private static func semantics(name: String, unit: MetricUnit) -> MetricSemantics {
        unit == .percent || name.contains("utilization") ? .utilization : (unitSemantics[unit] ?? .other)
    }
}

private struct OTLPExportRequest: Decodable {
    struct Empty: Decodable {}
    struct ResourceMetrics: Decodable {
        let resource: Attributes?, scopeMetrics: [ScopeMetrics]?
        struct Attributes: Decodable { let attributes: [KeyValue]? }
        struct ScopeMetrics: Decodable { let metrics: [Metric]? }
    }
    struct Series: Decodable { let dataPoints: [NumberDataPoint]?, aggregationTemporality: OTELTemporality?, isMonotonic: Bool? }
    struct CountedSeries: Decodable { let dataPoints: [Empty]? }
    struct Metric: Decodable {
        let name, unit: String?, gauge, sum: Series?
        let histogram, exponentialHistogram, summary: CountedSeries?

        var kindAndPoints: (OTLPMetricsDecoder.MetricKind, [NumberDataPoint]) {
            gauge.map { (.gauge, $0.dataPoints ?? []) }
                ?? sum.map { (.sum(temporality: $0.aggregationTemporality?.value, isMonotonic: $0.isMonotonic ?? false), $0.dataPoints ?? []) }
                ?? (.unsupported, [])
        }
        var dataPointCount: Int {
            gauge?.dataPoints?.count ?? sum?.dataPoints?.count
                ?? histogram?.dataPoints?.count ?? exponentialHistogram?.dataPoints?.count ?? summary?.dataPoints?.count ?? 0
        }
    }
    struct NumberDataPoint: Decodable {
        let attributes: [KeyValue]?, startTimeUnixNano: FlexibleInt<UInt64>?, timeUnixNano: FlexibleInt<UInt64>?
        let asDouble: Double?, asInt: FlexibleInt<Int64>?, flags: UInt32?
        var hasNoRecordedValue: Bool { OTLPDataPoint.hasNoRecordedValue(flags: flags ?? 0) }
        var dataPoint: OTLPDataPoint {
            let collected = OTLPMetricsDecoder.collectAttributes(attributes ?? [], rejectOnLimit: true)
            return OTLPDataPoint(
                attributes: collected.values, attributeViolation: collected.violation,
                startTimeUnixNano: startTimeUnixNano?.value, timeUnixNano: timeUnixNano?.value,
                value: asDouble.map(OTLPDataPoint.NumericValue.from) ?? asInt.map { .finite(Double($0.value)) } ?? .missing,
                flags: flags ?? 0
            )
        }
    }
    let resourceMetrics: [ResourceMetrics]?
}

private struct KeyValue: Decodable {
    struct Value: Decodable {
        let stringValue: String?, boolValue: Bool?, intValue: FlexibleInt<Int64>?, doubleValue: Double?
        var text: String? {
            stringValue ?? boolValue.map(String.init)
                ?? intValue.map { String($0.value) } ?? doubleValue.flatMap(OTLPMetricsDecoder.formatAttribute)
        }
    }
    let key: String?, value: Value?
}

/// OTLP's `AggregationTemporality`, which JSON writes as either the enum number or name.
private struct OTELTemporality: Decodable {
    let value: Int
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let raw = try? c.decode(Int.self) {
            value = raw
        } else if let text = try? c.decode(String.self) {
            switch text {
            case "AGGREGATION_TEMPORALITY_DELTA": value = 1
            case "AGGREGATION_TEMPORALITY_CUMULATIVE": value = 2
            default: value = 0
            }
        } else {
            value = 0
        }
    }
}

struct FlexibleInt<T: FixedWidthInteger & Decodable>: Decodable, Equatable {
    let value: T
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        // Proto3 JSON encodes 64-bit integers as strings; probe String first to avoid a thrown DecodingError per data point.
        guard let number = (try? c.decode(String.self)).flatMap(T.init) ?? (try? c.decode(T.self)) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "expected a \(T.self) or numeric string")
        }
        value = number
    }
}
