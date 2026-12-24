import Foundation
import Stat3Model

enum OTLPProtobufError: Error, Equatable {
    case truncated, malformedVarint, invalidTag, invalidUTF8, maxDepthExceeded
    case unsupportedWireType(UInt8)
    case unexpectedWireType(field: UInt64, wireType: UInt8)
}

/// Zero-dependency proto3 wire decoder for `opentelemetry.proto.collector.metrics.v1.ExportMetricsServiceRequest`.
enum OTLPProtobufDecoder {
    static let defaultMaxDepth = 32

    static func decodeOutcome(_ data: Data, now: Date = Date(), maxDepth: Int = defaultMaxDepth) throws -> OTLPDecodeOutcome {
        try OTLPMetricsDecoder.decodeOutcome(now: now) { state in
            try ProtobufReader.withReader(for: data, maxDepth: maxDepth) { reader in
                try reader.forEachSubmessage(field: 1) { try decodeResourceMetrics(&$0, state: &state) }
            }
        }
    }

    private static func decodeResourceMetrics(_ reader: inout ProtobufReader, state: inout OTLPMetricsDecoder.DecodeState) throws {
        var resourceAttrs = OTLPMetricsDecoder.AttributeAccumulator(rejectOnLimit: false), scopeRanges: [Range<Int>] = []
        try reader.forEachField { reader, field, wireType in
            switch field {
            case 1:
                try reader.readSubmessage(field: field, wireType: wireType) { sub in
                    try sub.forEachField(matching: 1) { try $0.readAttribute(field: 1, wireType: $1, into: &resourceAttrs) }
                }
            case 2: scopeRanges.append(try reader.readSubmessageRange(field: field, wireType: wireType))
            default: try reader.skipField(wireType: wireType)
            }
        }
        let resource = resourceAttrs.resourceID
        try reader.forEachRange(scopeRanges) { scopeReader in
            try scopeReader.forEachSubmessage(field: 2) { try decodeMetric(&$0, resource: resource, state: &state) }
        }
    }

    private static func countPoints(in ranges: [Range<Int>], using reader: ProtobufReader, excludingNoRecordedValue: Bool = false) throws -> Int {
        var count = 0
        try reader.forEachRange(ranges) { sub in
            try sub.forEachField(matching: 1) { r, wireType in
                if excludingNoRecordedValue {
                    if try !r.readSubmessage(field: 1, wireType: wireType, decode: hasNoRecordedValue) { count += 1 }
                } else {
                    _ = try r.readLengthDelimitedRange(field: 1, wireType: wireType)
                    count += 1
                }
            }
        }
        return count
    }

    private static func decodeMetric(_ reader: inout ProtobufReader, resource: ResourceID, state: inout OTLPMetricsDecoder.DecodeState) throws {
        var name: String?, unit: String?, dataField: UInt64?, dataRanges: [Range<Int>] = []
        try reader.forEachField { reader, field, wireType in
            switch field {
            case 1: name = try reader.readString(field: field, wireType: wireType)
            case 3: unit = try reader.readString(field: field, wireType: wireType)
            case 5, 7, 9, 10, 11:
                let range = try reader.readSubmessageRange(field: field, wireType: wireType)
                if dataField == field {
                    dataRanges.append(range)
                } else {
                    dataRanges = [range]
                    dataField = field
                }
            default: try reader.skipField(wireType: wireType)
            }
        }
        let kind: OTLPMetricsDecoder.MetricKind
        switch dataField {
        case 5?: kind = .gauge
        case 7?:
            var temporality: Int?, isMonotonic = false
            try reader.forEachRange(dataRanges) { scan in
                try scan.forEachField { sub, field, wireType in
                    switch field {
                    case 2: temporality = Int(exactly: try sub.readVarint(field: field, wireType: wireType)) ?? 0
                    case 3: isMonotonic = try sub.readVarint(field: field, wireType: wireType) != 0
                    default: try sub.skipField(wireType: wireType)
                    }
                }
            }
            kind = .sum(temporality: temporality, isMonotonic: isMonotonic)
        default: kind = .unsupported
        }

        try state.recordMetric(
            resource: resource, name: name, unit: unit, kind: kind,
            pointCount: { try countPoints(in: dataRanges, using: reader) },
            overflowCount: { try countPoints(in: dataRanges, using: reader, excludingNoRecordedValue: true) }
        ) { state, session in
            try reader.forEachRange(dataRanges) { sub in
                try sub.forEachSubmessage(field: 1) { pointReader in
                    try state.addPoint(to: &session, onOverflow: { try hasNoRecordedValue(&pointReader) }, decode: { try decodeNumberDataPoint(&pointReader) })
                }
            }
        }
    }

    private static func hasNoRecordedValue(_ reader: inout ProtobufReader) throws -> Bool {
        var flags: UInt32 = 0
        try reader.forEachField(matching: 8) { flags = UInt32(truncatingIfNeeded: try $0.readVarint(field: 8, wireType: $1)) }
        return OTLPDataPoint.hasNoRecordedValue(flags: flags)
    }

    private static func decodeNumberDataPoint(_ reader: inout ProtobufReader) throws -> OTLPDataPoint {
        var point = OTLPDataPoint(), attrs = OTLPMetricsDecoder.AttributeAccumulator(rejectOnLimit: true)
        try reader.forEachField { reader, field, wireType in
            switch field {
            case 2: point.startTimeUnixNano = try reader.readFixed64(field: field, wireType: wireType)
            case 3: point.timeUnixNano = try reader.readFixed64(field: field, wireType: wireType)
            case 4: point.value = .from(try reader.readDouble(field: field, wireType: wireType))
            case 6: point.value = .finite(Double(Int64(bitPattern: try reader.readFixed64(field: field, wireType: wireType))))
            case 7: try reader.readAttribute(field: field, wireType: wireType, into: &attrs)
            case 8: point.flags = UInt32(truncatingIfNeeded: try reader.readVarint(field: field, wireType: wireType))
            default: try reader.skipField(wireType: wireType)
            }
        }
        (point.attributes, point.attributeViolation) = (attrs.values, attrs.violation)
        return point
    }

    fileprivate static func decodeKeyValue(_ reader: inout ProtobufReader) throws -> (key: String, value: String?) {
        var key = "", text: String?
        try reader.forEachField { reader, field, wireType in
            switch field {
            case 1: key = try reader.readString(field: field, wireType: wireType)
            case 2: text = try reader.readSubmessage(field: field, wireType: wireType, decode: decodeAnyValue)
            default: try reader.skipField(wireType: wireType)
            }
        }
        return (key, text)
    }

    private static func decodeAnyValue(_ reader: inout ProtobufReader) throws -> String? {
        var text: String?
        try reader.forEachField { reader, field, wireType in
            switch field {
            case 1: text = try reader.readString(field: field, wireType: wireType)
            case 2: text = String(try reader.readVarint(field: field, wireType: wireType) != 0)
            case 3: text = String(Int64(bitPattern: try reader.readVarint(field: field, wireType: wireType)))
            case 4: text = OTLPMetricsDecoder.formatAttribute(try reader.readDouble(field: field, wireType: wireType))
            case 5, 6:
                // Descend with depth guard so crafted nested ArrayValue/KeyValueList cannot overflow the stack.
                try reader.readSubmessage(field: field, wireType: wireType) { sub in
                    var seen = 0
                    try sub.forEachField(matching: 1) { r, wire in
                        guard seen < OTLPMetricsDecoder.maxAttributesPerEntity else {
                            _ = try r.readLengthDelimitedRange(field: 1, wireType: wire)
                            return
                        }
                        seen += 1
                        try r.readSubmessage(field: 1, wireType: wire) {
                            _ = field == 5 ? try decodeAnyValue(&$0) as Any : try decodeKeyValue(&$0)
                        }
                    }
                }
                text = nil
            default: try reader.skipField(wireType: wireType)
            }
        }
        return text
    }
}

/// Proto3 wire encoder for `opentelemetry.proto.collector.metrics.v1.ExportMetricsServiceResponse`.
enum OTLPProtobufEncoder {
    static func encodeExportResponse(rejectedDataPoints: Int, errorMessage: String?) -> Data {
        guard rejectedDataPoints > 0 else { return Data() }
        var partial = Data(), response = Data()
        appendVarint(0x08, to: &partial)
        appendVarint(UInt64(bitPattern: Int64(rejectedDataPoints)), to: &partial)
        if let errorMessage, !errorMessage.isEmpty { appendLengthDelimited(Data(errorMessage.utf8), tag: 0x12, to: &partial) }
        appendLengthDelimited(partial, tag: 0x0A, to: &response)
        return response
    }

    static func appendLengthDelimited(_ payload: Data, tag: UInt64, to data: inout Data) {
        appendVarint(tag, to: &data)
        appendVarint(UInt64(payload.count), to: &data)
        data.append(payload)
    }

    static func appendVarint(_ value: UInt64, to data: inout Data) {
        var remaining = value
        while remaining >= 0x80 {
            data.append(UInt8(remaining & 0x7F) | 0x80)
            remaining >>= 7
        }
        data.append(UInt8(remaining))
    }
}

struct ProtobufReader {
    let bytes: UnsafeBufferPointer<UInt8>
    var cursor: Int, end: Int, depth = 0, maxDepth = OTLPProtobufDecoder.defaultMaxDepth

    static func withReader<T>(
        for data: Data, maxDepth: Int = OTLPProtobufDecoder.defaultMaxDepth,
        _ body: (inout ProtobufReader) throws -> T
    ) rethrows -> T {
        try data.withUnsafeBytes { raw in
            let buffer = raw.bindMemory(to: UInt8.self)
            var reader = ProtobufReader(bytes: buffer, cursor: 0, end: buffer.count, depth: 0, maxDepth: maxDepth)
            return try body(&reader)
        }
    }

    mutating func forEachField(_ body: (inout ProtobufReader, UInt64, UInt8) throws -> Void) throws {
        while cursor < end {
            let raw = try readVarint(), (field, wireType) = (raw >> 3, UInt8(raw & 0x07))
            guard field > 0, field <= 0x1FFF_FFFF else { throw OTLPProtobufError.invalidTag }
            guard wireType <= 2 || wireType == 5 else { throw OTLPProtobufError.unsupportedWireType(wireType) }
            try body(&self, field, wireType)
        }
    }

    mutating func readVarint() throws -> UInt64 {
        var result: UInt64 = 0, shift: UInt64 = 0
        while cursor < end {
            let byte = bytes[cursor]
            cursor += 1
            if shift == 63, byte > 0x01 { throw OTLPProtobufError.malformedVarint }
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 { return result }
            shift += 7
        }
        throw OTLPProtobufError.truncated
    }

    mutating func readVarint(field: UInt64, wireType: UInt8) throws -> UInt64 {
        try expect(0, field: field, actual: wireType)
        return try readVarint()
    }
    mutating func readFixed64(field: UInt64, wireType: UInt8) throws -> UInt64 {
        try expect(1, field: field, actual: wireType)
        guard end - cursor >= 8 else { throw OTLPProtobufError.truncated }
        let value = UInt64(littleEndian: UnsafeRawBufferPointer(bytes).loadUnaligned(fromByteOffset: cursor, as: UInt64.self))
        cursor += 8
        return value
    }
    mutating func readDouble(field: UInt64, wireType: UInt8) throws -> Double { Double(bitPattern: try readFixed64(field: field, wireType: wireType)) }
    mutating func readLengthDelimitedRange(field: UInt64? = nil, wireType: UInt8 = 2) throws -> Range<Int> {
        if let field { try expect(2, field: field, actual: wireType) }
        let length = try readVarint()
        guard length <= UInt64(end - cursor) else { throw OTLPProtobufError.truncated }
        let sliceEnd = cursor + Int(length)
        defer { cursor = sliceEnd }
        return cursor..<sliceEnd
    }
    mutating func readString(field: UInt64, wireType: UInt8) throws -> String {
        let range = try readLengthDelimitedRange(field: field, wireType: wireType)
        guard !range.isEmpty else { return "" }
        guard let text = String(bytes: bytes[range], encoding: .utf8) else {
            throw OTLPProtobufError.invalidUTF8
        }
        return text
    }
    mutating func readSubmessageRange(field: UInt64, wireType: UInt8) throws -> Range<Int> {
        try expect(2, field: field, actual: wireType)
        guard depth < maxDepth else { throw OTLPProtobufError.maxDepthExceeded }
        return try readLengthDelimitedRange()
    }
    func subreader(for range: Range<Int>) -> ProtobufReader {
        ProtobufReader(bytes: bytes, cursor: range.lowerBound, end: range.upperBound, depth: depth + 1, maxDepth: maxDepth)
    }
    func forEachRange(_ ranges: [Range<Int>], _ body: (inout ProtobufReader) throws -> Void) throws {
        for range in ranges {
            var sub = subreader(for: range)
            try body(&sub)
        }
    }
    mutating func readSubmessage<T>(field: UInt64, wireType: UInt8, decode: (inout ProtobufReader) throws -> T) throws -> T {
        var sub = subreader(for: try readSubmessageRange(field: field, wireType: wireType))
        return try decode(&sub)
    }
    mutating func readAttribute(field: UInt64, wireType: UInt8, into attrs: inout OTLPMetricsDecoder.AttributeAccumulator) throws {
        _ = try attrs.collect(
            next: { try readSubmessage(field: field, wireType: wireType, decode: OTLPProtobufDecoder.decodeKeyValue) },
            onOverflow: { _ = try readLengthDelimitedRange(field: field, wireType: wireType) }
        )
    }
    mutating func forEachField(matching target: UInt64, _ body: (inout ProtobufReader, UInt8) throws -> Void) throws {
        try forEachField { if $1 == target { try body(&$0, $2) } else { try $0.skipField(wireType: $2) } }
    }
    mutating func forEachSubmessage(field target: UInt64, decode: (inout ProtobufReader) throws -> Void) throws {
        try forEachField(matching: target) { try $0.readSubmessage(field: target, wireType: $1, decode: decode) }
    }
    func expect(_ expected: UInt8, field: UInt64, actual: UInt8) throws {
        guard actual == expected else { throw OTLPProtobufError.unexpectedWireType(field: field, wireType: actual) }
    }
    mutating func skipField(wireType: UInt8) throws {
        switch wireType {
        case 0: _ = try readVarint()
        case 1, 5:
            let count = wireType == 1 ? 8 : 4
            guard end - cursor >= count else { throw OTLPProtobufError.truncated }
            cursor += count
        case 2: _ = try readLengthDelimitedRange()
        default: throw OTLPProtobufError.unsupportedWireType(wireType)
        }
    }
}
