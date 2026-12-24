import Darwin
import Foundation
import XCTest
import zlib
@testable import Stat3Sources
import Stat3Model

enum OTLPTestSupport {
    static let baseTimeNanos: UInt64 = 1_700_000_000_000_000_000
    static let fixedNow = Date(timeIntervalSince1970: 1_750_000_000)
    static let beyondFutureSkewNanos = UInt64(fixedNow.timeIntervalSince1970 + 86_401) * 1_000_000_000
    static func tsNanos(_ offsetSeconds: UInt64 = 0) -> UInt64 { baseTimeNanos + offsetSeconds * 1_000_000_000 }
    static func ts(_ offsetSeconds: UInt64 = 0) -> String { String(tsNanos(offsetSeconds)) }

    // MARK: - JSON Fixtures & Builders

    static let jsonFixtureData = Data(jsonRequest(
        resource: jsonResource([jsonAttr("service.name", string: "fixture")]),
        scopes: [[
            jsonGauge("system.cpu.utilization", points: [jsonPoint(double: "0.25", attrs: [jsonAttr("cpu", string: "0")])]),
            jsonGauge("custom.disk.bytes", unit: "By", points: [#"{"timeUnixNano":1700000001000000000,"asInt":"2048"}"#]),
            jsonSum("custom.counter", monotonic: true, temporality: "2", points: [jsonPoint(time: ts(2), int: "7")]),
            #"{"name":"bad name!","gauge":{"dataPoints":[]}}"#,
        ]]
    ).utf8)

    static func jsonResource(_ attrs: [String]) -> String { #"{"attributes":[\#(attrs.joined(separator: ","))]}"# }
    static func jsonHistPoint(time: String = "1700000000000000000", count: String, sum: Int? = nil) -> String { #"{"timeUnixNano":"\#(time)","count":"\#(count)"\#(sum.map { #","sum":\#($0)"# } ?? "")}"# }
    static func jsonRequest(resource: String = "{}", scopes: [[String]]) -> String {
        #"{"resourceMetrics":[{"resource":\#(resource),"scopeMetrics":[\#(scopes.map { #"{"metrics":[\#($0.joined(separator: ","))]}"# }.joined(separator: ","))]}]}"#
    }
    static func jsonMetricsData(_ metrics: [String], resource: String = "{}") -> Data { Data(jsonRequest(resource: resource, scopes: [metrics]).utf8) }
    static func jsonAttr(_ key: String, string value: String) -> String { #"{"key":"\#(key)","value":{"stringValue":"\#(value)"}}"# }
    static func jsonAttr(_ key: String, int value: String) -> String { #"{"key":"\#(key)","value":{"intValue":"\#(value)"}}"# }
    static func jsonAttrs(_ prefix: String, valuePrefix: String, count: Int) -> [String] { (0..<count).map { jsonAttr("\(prefix)\($0)", string: "\(valuePrefix)\($0)") } }
    static func jsonSequentialPoints(count: Int, offset: Int = 0, double: String = "1") -> [String] { (offset..<(offset + count)).map { jsonPoint(time: "\(baseTimeNanos + UInt64($0))", double: double) } }
    static func jsonPoint(
        start: String? = nil, time: String? = "1700000000000000000",
        double: String? = nil, int: String? = nil, flags: Int? = nil, attrs: [String] = []
    ) -> String {
        let parts: [String?] = [
            attrs.isEmpty ? nil : #""attributes":[\#(attrs.joined(separator: ","))]"#,
            start.map { #""startTimeUnixNano":"\#($0)""# }, time.map { #""timeUnixNano":"\#($0)""# },
            double.map { #""asDouble":\#($0)"# }, int.map { #""asInt":"\#($0)""# }, flags.map { #""flags":\#($0)"# },
        ]
        return "{\(parts.compactMap { $0 }.joined(separator: ","))}"
    }
    private static func jsonMetric(_ name: String, unit: String = "1", kind: String, extra: String = "", points: [String]) -> String {
        #"{"name":"\#(name)","unit":"\#(unit)","\#(kind)":{\#(extra)"dataPoints":[\#(points.joined(separator: ","))]}}"#
    }
    static func jsonGauge(_ name: String, unit: String = "1", points: [String]) -> String { jsonMetric(name, unit: unit, kind: "gauge", points: points) }
    static func jsonSum(_ name: String, unit: String = "1", monotonic: Bool, temporality: String? = nil, points: [String]) -> String {
        jsonMetric(name, unit: unit, kind: "sum", extra: #""isMonotonic":\#(monotonic),\#(temporality.map { #""aggregationTemporality":\#($0),"# } ?? "")"#, points: points)
    }
    static func jsonUnsupported(_ name: String, kind: String, unit: String = "ms", points: [String] = []) -> String { jsonMetric(name, unit: unit, kind: kind, points: points) }

    static func deltaSumBadTimestampsJSON(beyondFutureSkew: UInt64) -> Data {
        jsonMetricsData([jsonSum("custom.delta.bad.ts", unit: "By", monotonic: true, temporality: "1", points: [
            jsonPoint(start: ts(0), time: nil, int: "10"), jsonPoint(start: ts(0), time: "0", int: "10"),
            jsonPoint(time: "100", int: "10"), jsonPoint(start: "\(beyondFutureSkew)", time: "\(beyondFutureSkew)", int: "10"),
        ])])
    }
    static let staleAttrsGaugeJSON = jsonGauge("custom.stale.attrs", points: [
        jsonPoint(double: "0", flags: 1, attrs: [jsonAttr("slot", string: "stale")]), jsonPoint(time: ts(1), double: "4.5"),
    ])
    static func overflowAttrsGaugeJSON(validCount: Int, cap: Int = OTLPMetricsDecoder.maxDataPointsPerRequest) -> String {
        jsonGauge("custom.overflow.attrs", points: jsonSequentialPoints(count: validCount) + [
            jsonPoint(time: "\(baseTimeNanos + UInt64(cap))", double: "0", flags: 1, attrs: [jsonAttr("slot", string: "stale")]),
            jsonPoint(time: "\(baseTimeNanos + UInt64(cap + 1))", double: "2", attrs: [jsonAttr("slot", string: "overflow")]),
        ])
    }
    static let omittedAttributeKeyJSON = jsonMetricsData([
        jsonGauge("custom.empty.key", points: [jsonPoint(double: "3.25", attrs: [#"{"value":{"stringValue":"anon"}}"#])]),
    ], resource: jsonResource([#"{"value":{"stringValue":"res-anon"}}"#]))

    enum AttributeByteCapCases {
        static let overVal = String(repeating: "v", count: OTLPMetricsDecoder.maxAttributeValueBytes + 1)
        static let pointAttrs: [[(String, String)]] = {
            let maxKey = OTLPMetricsDecoder.maxAttributeKeyBytes, maxVal = OTLPMetricsDecoder.maxAttributeValueBytes
            let chunks = (0..<8).map { (String(format: "k%023d", $0), String(repeating: "x", count: 1_000)) }
            return [
                [(String(repeating: "k", count: maxKey), "ok")], [("v", String(repeating: "v", count: maxVal))], chunks,
                [(String(repeating: "k", count: maxKey + 1), "ok")],
                [(String(repeating: "\u{20AC}", count: maxKey / 3 + 1), "ok")], // 86 chars = 258 UTF-8 bytes
                [("v", overVal)], chunks + [("a", "")],
            ]
        }()

        static func jsonGauge(_ name: String) -> String {
            OTLPTestSupport.jsonGauge(name, points: pointAttrs.enumerated().map {
                jsonPoint(time: ts(UInt64($0)), double: "\($0 + 1)", attrs: $1.map { jsonAttr($0.0, string: $0.1) })
            })
        }
        static func pbPayload(_ name: String) -> Data {
            ProtobufTestWriter.request { sm in
                sm.gaugeMetric(name) { gauge in
                    for (idx, attrs) in pointAttrs.enumerated() { gauge.dataPoint(time: tsNanos(UInt64(idx)), double: Double(idx + 1), attrs: attrs) }
                }
            }
        }
    }

    static func assertCoreFixtureSamples(in batch: SourceBatch, expectedResource: ResourceID? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        let cpu = try sample("system.cpu.utilization", in: batch, file: file, line: line)
        let disk = try sample("custom.disk.bytes", in: batch, file: file, line: line)
        let counter = try descriptor("custom.counter", in: batch, file: file, line: line)
        if let expectedResource { XCTAssertEqual(cpu.series.metric.resource, expectedResource, file: file, line: line) }
        XCTAssertEqual(cpu.series.attributes["cpu"], "0", file: file, line: line)
        XCTAssertEqual([cpu.value, disk.value, try sample("custom.counter", in: batch, file: file, line: line).value], [.scalar(0.25), .scalar(2_048), .scalar(7)], file: file, line: line)
        XCTAssertEqual([cpu.timestamp.timeIntervalSince1970, disk.timestamp.timeIntervalSince1970], [1_700_000_000, 1_700_000_001], file: file, line: line)
        XCTAssertEqual(disk.series.metric.name.rawValue, "custom.disk.bytes", file: file, line: line)
        XCTAssertTrue(counter.instrument == .sum && counter.temporality == .cumulative && counter.isMonotonic && counter.storesRate, file: file, line: line)
        XCTAssertEqual([counter.unit.ucum, counter.semantics.rawValue], ["1/s", MetricSemantics.rate.rawValue], file: file, line: line)
    }

    static func assertTemperatureDescriptors(_ names: [String], in batch: SourceBatch, file: StaticString = #filePath, line: UInt = #line) throws {
        for name in names {
            let desc = try descriptor(name, in: batch, file: file, line: line)
            XCTAssertTrue(desc.unit == .celsius && desc.semantics == .temperature, "\(name) must store canonical Celsius", file: file, line: line)
        }
    }

    // MARK: - Protobuf Fixtures & Response Decoder

    static func protobufFixturePayload() -> Data {
        ProtobufTestWriter.request(resource: {
            $0.stringAttr(1, "service.name", "pb-service")
            $0.stringAttr(1, "host.name", "mac-studio")
        }) { sm in
            sm.gaugeMetric("system.cpu.utilization") { $0.dataPoint(double: 0.25, attrs: [("cpu", "0")]) }
            sm.gaugeMetric("custom.disk.bytes", unit: "By") { $0.dataPoint(time: tsNanos(1), int: 2_048) }
            sm.sumMetric("custom.counter", temporality: 2, monotonic: true) { $0.dataPoint(time: tsNanos(2), int: 7) }
            sm.sumMetric("custom.fast.events", temporality: 1, monotonic: true) { $0.dataPoint(startTime: baseTimeNanos, time: baseTimeNanos + 100, int: 5) }
            sm.sumMetric("custom.queue.length", unit: "{item}", temporality: 2, monotonic: false) { $0.dataPoint(time: tsNanos(3), int: -4) }
            sm.sumMetric("custom.no.temp", temporality: nil, monotonic: true) { $0.dataPoint(time: tsNanos(3), int: 1) }
        }
    }

    static func nestedArrayAttributePayload(levels: Int) -> Data {
        func buildArray(_ depth: Int) -> Data {
            var w = ProtobufTestWriter()
            if depth <= 0 { w.string(1, "leaf") } else { w.message(5) { $0.bytes(1, buildArray(depth - 1)) } }
            return w.data
        }
        return ProtobufTestWriter.request { $0.gaugeMetric("custom.nested") { $0.dataPoint(double: 1.0) { $0.message(7) {
            $0.string(1, "nest")
            $0.bytes(2, buildArray(levels))
        } } } }
    }

    static func decodePartialSuccessResponse(_ data: Data) throws -> (rejectedDataPoints: Int64, errorMessage: String)? {
        guard !data.isEmpty else { return nil }
        return try ProtobufReader.withReader(for: data) { reader in
            var result: (Int64, String)?
            try reader.forEachField { reader, field, wireType in
                guard field == 1, wireType == 2 else { throw OTLPProtobufError.invalidTag }
                result = try reader.readSubmessage(field: field, wireType: wireType) { sub in
                    var rejected: Int64 = 0, message = ""
                    try sub.forEachField { sub, f, w in
                        switch f {
                        case 1: rejected = Int64(bitPattern: try sub.readVarint(field: f, wireType: w))
                        case 2: message = try sub.readString(field: f, wireType: w)
                        default: throw OTLPProtobufError.unexpectedWireType(field: f, wireType: w)
                        }
                    }
                    return (rejected, message)
                }
            }
            return result
        }
    }

    static func crc32(_ input: Data) -> UInt32 {
        input.isEmpty ? 0 : input.withUnsafeBytes { UInt32(truncatingIfNeeded: zlib.crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count))) }
    }
    static func crc32Patch(for prefix: Data, targetCRC32: UInt32) -> Data {
        var state = targetCRC32 ^ 0xFFFF_FFFF, patch = Data()
        for _ in 0..<32 { state = (state & 0x8000_0000) != 0 ? (((state ^ 0xEDB8_8320) << 1) | 1) : (state << 1) }
        appendLE(state ^ (crc32(prefix) ^ 0xFFFF_FFFF), to: &patch)
        return patch
    }
    static func gzipCompress(_ input: Data) throws -> Data { wrapGzipMember(deflate: try (input as NSData).compressed(using: .zlib) as Data, plaintext: input) }
    static func storedGzipMember(_ plaintext: Data) -> Data {
        var deflate = Data([0x01])
        let len = UInt16(plaintext.count)
        for v in [len, ~len] { appendLE(v, to: &deflate) }
        return wrapGzipMember(deflate: deflate + plaintext, plaintext: plaintext)
    }
    private static func wrapGzipMember(deflate: Data, plaintext: Data) -> Data {
        var out = Data([0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03]) + deflate
        for v in [crc32(plaintext), UInt32(truncatingIfNeeded: plaintext.count)] { appendLE(v, to: &out) }
        return out
    }
    static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    // MARK: - Assertions & Receiver Lifecycle

    static func otlpID(_ name: String, resource: ResourceID = "otlp") -> MetricIdentity { MetricIdentity(source: "otlp", resource: resource, name: MetricName(rawValue: name)) }
    static func sample(_ name: String, in batch: SourceBatch, file: StaticString = #filePath, line: UInt = #line) throws -> Sample { try XCTUnwrap(batch.samples.first { $0.series.metric.name.rawValue == name }, file: file, line: line) }
    static func descriptor(_ name: String, in batch: SourceBatch, file: StaticString = #filePath, line: UInt = #line) throws -> MetricDescriptor { try XCTUnwrap(batch.descriptors.first { $0.identity.name.rawValue == name }, file: file, line: line) }
    static func assertScalar(_ value: SampleValue?, equals expected: Double, accuracy: Double = 1e-3, file: StaticString = #filePath, line: UInt = #line) {
        guard case .scalar(let actual) = value else { return XCTFail("expected scalar, got \(String(describing: value))", file: file, line: line) }
        XCTAssertEqual(actual, expected, accuracy: accuracy, file: file, line: line)
    }
    static func assertOutcome(
        _ outcome: OTLPDecodeOutcome, samples expectedSamples: Int, rejected expectedRejected: Int,
        unavailableEmpty: Bool = false, errorContaining: [String] = [], errorExcluding: [String] = [],
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        XCTAssertEqual([outcome.batch.samples.count, outcome.rejectedDataPoints], [expectedSamples, expectedRejected], file: file, line: line)
        if unavailableEmpty { XCTAssertTrue(outcome.batch.unavailable.isEmpty, "unexpected unavailable: \(outcome.batch.unavailable)", file: file, line: line) }
        if expectedRejected == 0 {
            XCTAssertNil(outcome.errorMessage, file: file, line: line)
        } else if !errorContaining.isEmpty || !errorExcluding.isEmpty {
            let message = try XCTUnwrap(outcome.errorMessage, file: file, line: line)
            for s in errorContaining { XCTAssertTrue(message.contains(s), "expected '\(s)' in '\(message)'", file: file, line: line) }
            for s in errorExcluding { XCTAssertFalse(message.contains(s), "unexpected '\(s)' in '\(message)'", file: file, line: line) }
        }
    }
    static func assertSourceError(_ reason: UnavailableReason?, containing substring: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        guard case .sourceError(let message) = reason else { return XCTFail("expected sourceError, got \(String(describing: reason))", file: file, line: line) }
        if let substring { XCTAssertTrue(message.contains(substring), "expected '\(substring)' in '\(message)'", file: file, line: line) }
        else { XCTAssertFalse(message.isEmpty, "sourceError message should not be empty", file: file, line: line) }
    }
    static func assertProtobufPartialSuccess(_ body: Data, rejected expected: Int64, file: StaticString = #filePath, line: UInt = #line) throws {
        let partial = try XCTUnwrap(decodePartialSuccessResponse(body), file: file, line: line)
        XCTAssertEqual(partial.rejectedDataPoints, expected, file: file, line: line)
        XCTAssertFalse(partial.errorMessage.isEmpty, file: file, line: line)
    }
    static func assertHTTPResponse(_ raw: String, status: String, headers: [String] = [], label: String = "", file: StaticString = #filePath, line: UInt = #line) {
        let context = label.isEmpty ? "got: \(raw)" : "\(label) — got: \(raw)", lowered = raw.lowercased()
        XCTAssertTrue(raw.hasPrefix("HTTP/1.1 \(status)\r\n"), context, file: file, line: line)
        for header in headers { XCTAssertTrue(lowered.contains(header.lowercased()), "missing '\(header)' in \(context)", file: file, line: line) }
    }

    // MARK: - Loopback HTTP & Socket Helpers

    static func startReady(_ receiver: OTLPReceiver) async throws -> UInt16 {
        do {
            try await receiver.start()
            return try await receiver.waitUntilReady()
        } catch {
            await receiver.stop()
            throw XCTSkip("loopback listener unavailable: \(error)")
        }
    }
    static func withRunningReceiver(_ receiver: OTLPReceiver, _ body: (OTLPReceiver, UInt16) async throws -> Void) async throws {
        let port = try await startReady(receiver)
        do { try await body(receiver, port) } catch {
            await receiver.stop()
            throw error
        }
        await receiver.stop()
    }
    static func nextBatch(from receiver: OTLPReceiver) -> Task<SourceBatch?, Never> { Task { await receiver.batches.first { _ in true } } }
    static func nextBatches(from receiver: OTLPReceiver, count: Int) -> Task<[SourceBatch], Never> { Task { await receiver.batches.prefix(count).reduce(into: []) { $0.append($1) } } }
    static func waitUntil(timeout: TimeInterval, _ message: String = "", file: StaticString = #filePath, line: UInt = #line, predicate: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        let met = await predicate()
        XCTAssertTrue(met, message.isEmpty ? "condition not met within \(timeout)s" : message, file: file, line: line)
    }

    static func post(port: UInt16, contentType: String = "application/json", bodyData: Data, headers: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/v1/metrics")))
        (request.httpMethod, request.httpBody) = ("POST", bodyData)
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, try XCTUnwrap(response as? HTTPURLResponse))
    }
    static func postAndReceive(
        receiver: OTLPReceiver, port: UInt16, contentType: String = "application/json",
        bodyData: Data, headers: [String: String] = [:], file: StaticString = #filePath, line: UInt = #line
    ) async throws -> (body: Data, http: HTTPURLResponse, batch: SourceBatch) {
        let batchTask = nextBatch(from: receiver)
        let (body, http) = try await post(port: port, contentType: contentType, bodyData: bodyData, headers: headers)
        guard http.statusCode == 200 else {
            batchTask.cancel()
            XCTFail("expected 200 OK, got \(http.statusCode): \(String(decoding: body, as: UTF8.self))", file: file, line: line)
            throw OTLPReceiverError.notReady
        }
        let received = await batchTask.value
        return (body, http, try XCTUnwrap(received, file: file, line: line))
    }
    static func assertPostStatus(port: UInt16, contentType: String = "application/json", bodyData: Data, headers: [String: String] = [:], equals expected: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
        let (_, http) = try await post(port: port, contentType: contentType, bodyData: bodyData, headers: headers)
        XCTAssertEqual(http.statusCode, expected, file: file, line: line)
    }

    static func httpRequest(port: UInt16, method: String = "POST", contentType: String? = "application/json", headers: [String] = [], body: Data = Data()) -> Data {
        Data((["\(method) /v1/metrics HTTP/1.1", "Host: 127.0.0.1:\(port)"] + (contentType.map { ["Content-Type: \($0)"] } ?? []) + headers + ["", ""]).joined(separator: "\r\n").utf8) + body
    }
    static func sendOnSocket(_ fd: Int32, port: UInt16, method: String = "POST", contentType: String? = "application/json", headers: [String] = [], body: Data = Data(), singleResponse: Bool = true, timeoutMs: Int32 = 2_000) throws -> String {
        try sendAll(httpRequest(port: port, method: method, contentType: contentType, headers: headers, body: body), to: fd)
        return readResponse(from: fd, timeoutMs: timeoutMs, singleResponse: singleResponse)
    }
    static func sendRaw(_ data: Data, port: UInt16, timeoutMs: Int32 = 2_000) throws -> String {
        let fd = try loopbackSocket(port: port)
        defer { Darwin.close(fd) }
        try sendAll(data, to: fd)
        return readResponse(from: fd, timeoutMs: timeoutMs)
    }
    static func encodeChunked(_ input: Data, chunkSize: Int) -> Data {
        var out = Data(), offset = input.startIndex
        while offset < input.endIndex {
            let end = input.index(offset, offsetBy: min(chunkSize, input.distance(from: offset, to: input.endIndex)))
            out.append(Data("\(String(input.distance(from: offset, to: end), radix: 16))\r\n".utf8) + input[offset..<end] + Data("\r\n".utf8))
            offset = end
        }
        return out + Data("0\r\n\r\n".utf8)
    }
    static func withSocket(port: UInt16, bind: Bool = false, _ body: (Int32) async throws -> Void) async throws {
        let fd = try loopbackSocket(port: port, bind: bind)
        defer { Darwin.close(fd) }
        try await body(fd)
    }
    /// Binds a loopback listener on an OS-assigned port (`127.0.0.1:0`) without `SO_REUSEADDR`.
    static func withEphemeralBoundSocket(_ body: (Int32, UInt16) async throws -> Void) async throws {
        let fd = try loopbackSocket(port: 0, bind: true)
        defer { Darwin.close(fd) }
        var assigned = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &length) == 0 }
        }
        guard ok else { throw OTLPReceiverError.listenerFailed("test getsockname: errno \(errno)") }
        try await body(fd, UInt16(bigEndian: assigned.sin_port))
    }
    /// Reserves and releases an OS-assigned loopback port for tests that verify same-port rebind.
    static func freeLoopbackPort() throws -> UInt16 {
        let fd = try loopbackSocket(port: 0, bind: true)
        defer { Darwin.close(fd) }
        var assigned = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &assigned) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &length) == 0 }
        }
        guard ok else { throw OTLPReceiverError.listenerFailed("test getsockname: errno \(errno)") }
        return UInt16(bigEndian: assigned.sin_port)
    }
    /// Connects to loopback (`bind: false`) or occupies a port without `SO_REUSEADDR` (`bind: true`).
    static func loopbackSocket(port: UInt16, bind: Bool = false) throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw OTLPReceiverError.listenerFailed("test socket: errno \(errno)") }
        var noSigPipe: Int32 = 1
        if !bind { Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)) }
        var address = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                                  sin_port: port.bigEndian, sin_addr: in_addr(s_addr: Darwin.inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        let ok = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                let size = socklen_t(MemoryLayout<sockaddr_in>.size)
                return bind ? (Darwin.bind(fd, $0, size) == 0 && Darwin.listen(fd, 1) == 0) : (Darwin.connect(fd, $0, size) == 0)
            }
        }
        guard ok else {
            let code = errno
            Darwin.close(fd)
            throw OTLPReceiverError.listenerFailed("test \(bind ? "bind" : "connect"): errno \(code)")
        }
        return fd
    }
    static func sendAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let written = Darwin.send(descriptor, base.advanced(by: sent), raw.count - sent, 0)
                guard written > 0 else { throw OTLPReceiverError.listenerFailed("test send: errno \(errno)") }
                sent += written
            }
        }
    }
    static func readResponse(from descriptor: Int32, timeoutMs: Int32, singleResponse: Bool = false) -> String {
        var timeout = timeval(tv_sec: Int(timeoutMs / 1_000), tv_usec: Int32((timeoutMs % 1_000) * 1_000))
        Darwin.setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let delimiter = Data("\r\n\r\n".utf8)
        var result = Data(), buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            if singleResponse, let range = result.range(of: delimiter) {
                let length = String(decoding: result[..<range.lowerBound], as: UTF8.self).components(separatedBy: "\r\n").compactMap { line -> Int? in
                    line.lowercased().hasPrefix("content-length:") ? Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) : nil
                }.first ?? 0
                if result.count >= range.upperBound + length { break }
            }
            let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
            if count > 0 { result.append(contentsOf: buffer[..<count]) } else { break }
        }
        return String(decoding: result, as: UTF8.self)
    }
}

struct ProtobufTestWriter {
    var data = Data()

    static func request(resource: ((inout ProtobufTestWriter) -> Void)? = nil, metrics: (inout ProtobufTestWriter) -> Void) -> Data {
        var writer = ProtobufTestWriter()
        writer.message(1) {
            if let resource { $0.message(1, resource) }
            $0.message(2, metrics)
        }
        return writer.data
    }
    mutating func metric(_ name: String, unit: String = "1", _ body: (inout ProtobufTestWriter) -> Void) {
        message(2) {
            $0.string(1, name)
            $0.string(3, unit)
            body(&$0)
        }
    }
    mutating func gaugeMetric(_ name: String, unit: String = "1", _ body: (inout ProtobufTestWriter) -> Void) { metric(name, unit: unit) { $0.message(5, body) } }
    mutating func sumMetric(_ name: String, unit: String = "1", temporality: UInt64?, monotonic: Bool, _ body: (inout ProtobufTestWriter) -> Void) {
        metric(name, unit: unit) { $0.message(7) {
            if let temporality { $0.varint(2, temporality) }
            $0.bool(3, monotonic)
            body(&$0)
        } }
    }
    mutating func unsupportedMetric(_ name: String, field: UInt64, unit: String = "ms", temporality: UInt64? = nil, pointTimes: [UInt64] = []) {
        metric(name, unit: unit) { $0.message(field) { body in
            if let temporality { body.varint(2, temporality) }
            for t in pointTimes { body.message(1) { $0.fixed64(3, t) } }
        } }
    }
    mutating func dataPoint(
        startTime: UInt64? = nil, time: UInt64? = OTLPTestSupport.baseTimeNanos, double: Double? = nil,
        int: Int64? = nil, flags: UInt64? = nil, attrs: [(String, String)] = [], extra: ((inout ProtobufTestWriter) -> Void)? = nil
    ) {
        message(1) { dp in
            if let startTime { dp.fixed64(2, startTime) }
            if let time { dp.fixed64(3, time) }
            if let double { dp.double(4, double) }
            if let int { dp.fixed64(6, UInt64(bitPattern: int)) }
            for (key, value) in attrs { dp.stringAttr(7, key, value) }
            if let flags { dp.varint(8, flags) }
            extra?(&dp)
        }
    }
    mutating func sequentialPoints(count: Int, offset: Int = 0, double: Double = 1.0) { for i in offset..<(offset + count) { dataPoint(time: OTLPTestSupport.baseTimeNanos + UInt64(i), double: double) } }
    mutating func stringAttr(_ field: UInt64 = 7, _ key: String, _ value: String) { keyValue(field, key: key) { $0.string(1, value) } }
    mutating func varint(_ field: UInt64, _ value: UInt64) {
        tag(field, wire: 0)
        OTLPProtobufEncoder.appendVarint(value, to: &data)
    }
    mutating func int64(_ field: UInt64, _ value: Int64) { varint(field, UInt64(bitPattern: value)) }
    mutating func bool(_ field: UInt64, _ value: Bool) { varint(field, value ? 1 : 0) }
    mutating func double(_ field: UInt64, _ value: Double) { fixed64(field, value.bitPattern) }
    mutating func string(_ field: UInt64, _ value: String) { bytes(field, Data(value.utf8)) }
    mutating func fixed64(_ field: UInt64, _ value: UInt64) { appendFixed(field, wireType: 1, value) }
    mutating func fixed32(_ field: UInt64, _ value: UInt32) { appendFixed(field, wireType: 5, value) }
    mutating func bytes(_ field: UInt64, _ value: Data) { OTLPProtobufEncoder.appendLengthDelimited(value, tag: (field << 3) | 2, to: &data) }
    mutating func message(_ field: UInt64, _ build: (inout ProtobufTestWriter) -> Void) {
        var nested = ProtobufTestWriter()
        build(&nested)
        bytes(field, nested.data)
    }
    mutating func keyValue(_ field: UInt64, key: String, value: (inout ProtobufTestWriter) -> Void) {
        message(field) {
            $0.string(1, key)
            $0.message(2, value)
        }
    }
    private mutating func tag(_ field: UInt64, wire: UInt8) { OTLPProtobufEncoder.appendVarint((field << 3) | UInt64(wire), to: &data) }
    private mutating func appendFixed<T: FixedWidthInteger>(_ field: UInt64, wireType: UInt8, _ value: T) {
        tag(field, wire: wireType)
        OTLPTestSupport.appendLE(value, to: &data)
    }
}
