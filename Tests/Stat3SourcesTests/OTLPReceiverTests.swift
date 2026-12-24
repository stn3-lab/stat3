import Darwin
import Foundation
import Network
import os
import XCTest
@testable import Stat3Sources
import Stat3Model

final class OTLPReceiverTests: XCTestCase {
    private typealias T = OTLPTestSupport
    private static let sharedBox = OSAllocatedUnfairLock<(receiver: OTLPReceiver, port: UInt16)?>(initialState: nil)
    private static let gzipHeader = ["Content-Encoding": "gzip"], pbType = "application/x-protobuf", emptyJSON = Data("{}".utf8)

    override class func tearDown() {
        let receiver = sharedBox.withLock { box -> OTLPReceiver? in
            let current = box?.receiver
            box = nil
            return current
        }
        if let receiver {
            let done = DispatchSemaphore(value: 0)
            Task {
                await receiver.stop()
                done.signal()
            }
            _ = done.wait(timeout: .now() + 2)
        }
        super.tearDown()
    }

    private func assertAsyncEqual<T: Equatable>(_ actual: T, _ expected: T, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual, expected, file: file, line: line)
    }
    private func sharedRunningReceiver() async throws -> (OTLPReceiver, UInt16) {
        if let existing = Self.sharedBox.withLock({ $0 }) { return existing }
        let receiver = OTLPReceiver.ephemeralForTesting(maxBodyBytes: 2_048), port = try await T.startReady(receiver)
        Self.sharedBox.withLock { $0 = (receiver, port) }
        return (receiver, port)
    }
    private func assertGzipError(_ data: Data, maxOutputBytes: Int, equals expected: GzipError, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try OTLPGzipDecoder.decompress(data, maxOutputBytes: maxOutputBytes), file: file, line: line) { XCTAssertEqual($0 as? GzipError, expected, file: file, line: line) }
    }
    private func recordStates(on receiver: OTLPReceiver) -> OSAllocatedUnfairLock<[OTLPListenerState]> {
        let seen = OSAllocatedUnfairLock<[OTLPListenerState]>(initialState: [])
        receiver.onListenerStateChange = { state in seen.withLock { $0.append(state) } }
        return seen
    }
    private func connectStalled(port: UInt16) throws -> Int32 {
        let fd = try T.loopbackSocket(port: port)
        try T.sendAll(Data("POST /v1/metrics HTTP/1.1\r\n".utf8), to: fd)
        return fd
    }
    private static func isFailed(_ state: OTLPListenerState) -> Bool { if case .failed = state { true } else { false } }
    private static func contentLength(_ body: Data, close: Bool = false) -> [String] { ["Content-Length: \(body.count)"] + (close ? ["Connection: close"] : []) }
    private func assertListening(_ receiver: OTLPReceiver, port: UInt16, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual([receiver.listenerState, receiver.boundPort.map(OTLPListenerState.listening)], [.listening(port: port), .listening(port: port)], file: file, line: line)
    }
    private func assertStopped(_ receiver: OTLPReceiver, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(receiver.listenerState == .stopped && receiver.boundPort == nil, file: file, line: line)
    }
    private func waitForConnections(_ receiver: OTLPReceiver, equals count: Int, file: StaticString = #filePath, line: UInt = #line) async { await T.waitUntil(timeout: 2, file: file, line: line) { receiver.activeConnectionCount == count } }
    private func assertAsyncThrows(_ message: String = "", file: StaticString = #filePath, line: UInt = #line, _ operation: () async throws -> Void, verify: (Error) -> Void = { _ in }) async {
        do {
            try await operation()
            XCTFail(message, file: file, line: line)
        } catch { verify(error) }
    }
    private func gzipRepeated(_ byte: UInt8, count: Int) throws -> Data { try T.gzipCompress(Data(repeating: byte, count: count)) }
    private func assertRawStatus(port: UInt16, method: String = "POST", contentType: String? = "application/json", headers: [String] = [], body: Data = Data(), status: String, responseHeaders: [String] = [], label: String = "", file: StaticString = #filePath, line: UInt = #line) throws {
        T.assertHTTPResponse(try T.sendRaw(T.httpRequest(port: port, method: method, contentType: contentType, headers: headers, body: body), port: port), status: status, headers: responseHeaders, label: label, file: file, line: line)
    }
    @discardableResult
    private func assertHealth(_ receiver: OTLPReceiver, received: Int, dropped: Int, notice: SourceHealth.Notice? = nil, file: StaticString = #filePath, line: UInt = #line) throws -> SourceHealth {
        let health = try XCTUnwrap(receiver.healthBySource["otlp"], file: file, line: line)
        XCTAssertEqual([health.receivedBatches, health.droppedBatches], [received, dropped], file: file, line: line)
        if let notice { XCTAssertEqual(health.notice, notice, file: file, line: line) }
        return health
    }
    private func startConflictingReceiver(verify: (OTLPReceiver, OSAllocatedUnfairLock<[OTLPListenerState]>) async throws -> Void = { _, _ in }) async throws -> OTLPReceiver {
        var conflicting: OTLPReceiver?
        try await T.withEphemeralBoundSocket { _, port in
            let receiver = OTLPReceiver(port: port), seen = recordStates(on: receiver)
            conflicting = receiver
            _ = try? await receiver.start()
            await T.waitUntil(timeout: 2) { receiver.listenerState.map(Self.isFailed) ?? false }
            XCTAssertEqual(receiver.listenerState, .failed(.addressInUse))
            try await verify(receiver, seen)
        }
        return try XCTUnwrap(conflicting)
    }
    private func assertJSONDelivered(receiver: OTLPReceiver, port: UInt16, bodyData: Data = OTLPTestSupport.jsonFixtureData, headers: [String: String] = [:], expectedSamples: Int = 3, file: StaticString = #filePath, line: UInt = #line) async throws -> SourceBatch {
        let (body, _, received) = try await T.postAndReceive(receiver: receiver, port: port, bodyData: bodyData, headers: headers, file: file, line: line)
        XCTAssertTrue(String(decoding: body, as: UTF8.self) == "{}" && received.samples.count == expectedSamples, file: file, line: line)
        return received
    }
    private func assertKeepAliveSequence(
        port: UInt16, contentType: String = "application/json",
        requests: [(label: String, headers: [String], body: Data, single: Bool, expected: [String])],
        onEach: (Bool) -> Void = { _ in }
    ) async throws {
        try await T.withSocket(port: port) { client in
            for r in requests {
                T.assertHTTPResponse(try T.sendOnSocket(client, port: port, contentType: contentType, headers: r.headers, body: r.body, singleResponse: r.single),
                                     status: "200 OK", headers: r.expected, label: r.label)
                onEach(r.single)
            }
        }
    }

    func testBatchesDroppedByAFullQueueTerminatedDeliveryAndArrivalLag() async throws {
        // Full delivery queue returns 429 with Retry-After, preserves keep-alive, and recovers once drained.
        try await T.withRunningReceiver(OTLPReceiver.ephemeralForTesting(bufferSize: 2)) { receiver, port in
            for index in 0..<5 {
                let (_, http) = try await T.post(port: port, bodyData: T.jsonFixtureData)
                XCTAssertEqual(http.statusCode, index < 2 ? 200 : 429)
                if index >= 2 { XCTAssertEqual(http.value(forHTTPHeaderField: "Retry-After"), "1") }
            }
            try assertHealth(receiver, received: 2, dropped: 3, notice: .dropped)
            try await T.withSocket(port: port) { client in
                T.assertHTTPResponse(try T.sendOnSocket(client, port: port, headers: Self.contentLength(T.jsonFixtureData), body: T.jsonFixtureData), status: "429 Too Many Requests", headers: ["retry-after: 1\r\n", "connection: keep-alive\r\n"])
                let drained = await T.nextBatch(from: receiver).value
                XCTAssertNotNil(drained)
                T.assertHTTPResponse(try T.sendOnSocket(client, port: port, headers: Self.contentLength(T.jsonFixtureData, close: true), body: T.jsonFixtureData, singleResponse: false), status: "200 OK")
                XCTAssertEqual(receiver.healthBySource["otlp"]?.receivedBatches, 3)
            }
        }

        // Terminated downstream consumer returns 503 and closes connection without counting batches.
        try await T.withRunningReceiver(OTLPReceiver.ephemeralForTesting()) { receiver, port in
            let started = AsyncStream<Void>.makeStream()
            let consumer = Task {
                var iterator = receiver.batches.makeAsyncIterator()
                started.continuation.yield()
                _ = await iterator.next()
            }
            for await _ in started.stream { break }
            try await Task.sleep(for: .milliseconds(20))
            consumer.cancel()
            await consumer.value
            try assertRawStatus(port: port, headers: Self.contentLength(T.jsonFixtureData), body: T.jsonFixtureData, status: "503 Service Unavailable", responseHeaders: ["connection: close\r\n"])
            await waitForConnections(receiver, equals: 0)
            try assertHealth(receiver, received: 0, dropped: 0)
        }
        // Minute-old sample timestamp surfaces as lagged arrival health.
        try await T.withRunningReceiver(OTLPReceiver.ephemeralForTesting()) { receiver, port in
            let nanos = Int(Date().addingTimeInterval(-60).timeIntervalSince1970 * 1_000_000_000)
            _ = try await T.postAndReceive(receiver: receiver, port: port, bodyData: T.jsonMetricsData([T.jsonGauge("custom.late", points: [T.jsonPoint(time: "\(nanos)", double: "1")])]))
            XCTAssertGreaterThan(try XCTUnwrap(try assertHealth(receiver, received: 1, dropped: 0, notice: .lagged).timestampLag), 50, "a minute-old timestamp arrives a minute late")
        }
    }

    func testBackpressurePreservesAcceptedFIFOBatches() async throws {
        try await T.withRunningReceiver(OTLPReceiver.ephemeralForTesting(bufferSize: 2)) { receiver, port in
            func postMetric(_ name: String) async throws -> Int {
                try await T.post(port: port, bodyData: T.jsonMetricsData([T.jsonGauge(name, points: [T.jsonPoint(double: "1")])])).1.statusCode
            }
            var statuses: [Int] = []
            for index in 0..<4 { statuses.append(try await postMetric("custom.fifo.\(index)")) }
            XCTAssertEqual(statuses, [200, 200, 429, 429])
            assertAsyncEqual((await T.nextBatches(from: receiver, count: 2).value).compactMap { $0.samples.first?.series.metric.name.rawValue }, ["custom.fifo.0", "custom.fifo.1"])
            assertAsyncEqual(try await postMetric("custom.fifo.4"), 200)
            let afterDrain = await T.nextBatch(from: receiver).value
            XCTAssertEqual(try XCTUnwrap(afterDrain).samples.first?.series.metric.name.rawValue, "custom.fifo.4")
        }
    }

    func testProtobufIngestionCorruptGzipChunkedAndUnsupportedMediaType() async throws {
        let (receiver, port) = try await sharedRunningReceiver()
        let protobufPayload = T.protobufFixturePayload(), compressed = try T.gzipCompress(protobufPayload)

        for (bodyData, headers) in [(protobufPayload, [:]), (compressed, Self.gzipHeader)] {
            let (body, http, received) = try await T.postAndReceive(receiver: receiver, port: port, contentType: Self.pbType, bodyData: bodyData, headers: headers)
            XCTAssertEqual(http.value(forHTTPHeaderField: "Content-Type"), Self.pbType)
            try T.assertProtobufPartialSuccess(body, rejected: 1)
            XCTAssertEqual(received.samples.count, 5)
        }
        try await T.assertPostStatus(port: port, contentType: Self.pbType, bodyData: Data([0x0A, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]), equals: 400)

        let batchTask = T.nextBatches(from: receiver, count: 2)
        try await assertKeepAliveSequence(port: port, contentType: Self.pbType, requests: [
            ("respA", ["Content-Encoding: gzip", "Transfer-Encoding: chunked"], T.encodeChunked(compressed, chunkSize: 23), true, ["content-type: application/x-protobuf", "connection: keep-alive"]),
            ("respB", Self.contentLength(protobufPayload, close: true), protobufPayload, false, []),
        ])
        assertAsyncEqual(await batchTask.value.count, 2)
        try await T.assertPostStatus(port: port, contentType: "text/plain", bodyData: Data(), equals: 415)
    }

    /// Bind conflict, POSIX issue mapping, stop/no-restart, rebind, start/stop race, waitUntilReady unblocking, and LoopbackEndpoint.
    func testListenerLifecycleBindConflictRebindRaceAndEndpoint() async throws {
        let conflict = try await startConflictingReceiver { receiver, seen in
            XCTAssertNil(receiver.boundPort)
            await T.waitUntil(timeout: 2) { seen.withLock { $0.contains(where: Self.isFailed) } }
            await assertAsyncThrows("a failed listener must not report a bound port") { _ = try await receiver.waitUntilReady(timeout: 0.5) }
        }
        await conflict.stop()
        for (code, expected) in [
            (POSIXErrorCode.EADDRINUSE, OTLPListenerIssue.addressInUse), (.EACCES, .permissionDenied),
            (.EADDRNOTAVAIL, .addressUnavailable), (.ENETDOWN, .networkDown),
        ] { XCTAssertEqual(OTLPReceiver.issue(for: NWError.posix(code)), expected) }
        guard case .other(let detail) = OTLPReceiver.issue(for: NWError.posix(.ECONNRESET)) else { return XCTFail("unmapped POSIX errors must fall back to .other") }
        XCTAssertFalse(detail.isEmpty)

        // Stopped receiver refuses restart; listening -> stopped notifies observers and allows immediate rebind.
        let stopped = OTLPReceiver()
        await stopped.stop()
        await assertAsyncThrows("a stopped receiver must not restart", { try await stopped.start() }) { XCTAssertTrue($0 is OTLPReceiverError) }

        let first = OTLPReceiver.ephemeralForTesting(), seen = recordStates(on: first)
        let boundFirst = try await T.startReady(first)
        assertListening(first, port: boundFirst)
        await T.waitUntil(timeout: 2) { seen.withLock { $0.contains(.listening(port: boundFirst)) } }
        await first.stop()
        assertStopped(first)
        let lifecycle = seen.withLock { $0 }
        XCTAssertTrue(lifecycle.first == .starting && lifecycle.last == .stopped && lifecycle.contains(.listening(port: boundFirst)))
        try await Task.sleep(for: .milliseconds(50))
        assertStopped(first)
        try await T.withRunningReceiver(OTLPReceiver(port: boundFirst)) { second, boundSecond in
            XCTAssertEqual(boundSecond, boundFirst)
            assertListening(second, port: boundFirst)
        }

        let endpoint = try LoopbackEndpoint(port: 14_334), duplicate = try LoopbackEndpoint(port: 14_334), other = try LoopbackEndpoint(port: 14_335)
        XCTAssertTrue(LoopbackEndpoint.host == "127.0.0.1" && endpoint.host == "127.0.0.1" && endpoint.port == 14_334 && OTLPReceiver(endpoint: endpoint).port == 14_334
                      && OTLPReceiver(endpoint: endpoint).endpoint == endpoint && endpoint == duplicate && endpoint != other && Set([endpoint, duplicate, other]).count == 2)
        XCTAssertThrowsError(try LoopbackEndpoint(port: 0)) { XCTAssertEqual($0 as? OTLPReceiverError, .invalidPort) }

        // Start/stop race frees port cleanly; stop unblocks waitUntilReady, cancels connections, finishes batches, and is idempotent.
        let racePort = try T.freeLoopbackPort(), racer = OTLPReceiver(port: racePort), start = Task { try await racer.start() }
        await Task.yield()
        await racer.stop()
        _ = try? await start.value
        try await Task.sleep(for: .milliseconds(50))
        assertStopped(racer)
        await T.waitUntil(timeout: 0.6, "a listener left running after stop still owns the port") {
            guard let fd = try? T.loopbackSocket(port: racePort, bind: true) else { return false }
            Darwin.close(fd)
            return true
        }
        let unstarted = OTLPReceiver.ephemeralForTesting(), waitStart = Date(), waitTask = Task { try await unstarted.waitUntilReady(timeout: 5) }
        try await Task.sleep(for: .milliseconds(30))
        await unstarted.stop()
        await assertAsyncThrows("stop must unblock waitUntilReady", { _ = try await waitTask.value }) { XCTAssertEqual($0 as? OTLPReceiverError, .notReady) }
        XCTAssertLessThan(Date().timeIntervalSince(waitStart), 2)

        let connReceiver = OTLPReceiver.ephemeralForTesting(connectionIdleTimeout: 10)
        let stalled = try connectStalled(port: try await T.startReady(connReceiver))
        defer { Darwin.close(stalled) }
        await waitForConnections(connReceiver, equals: 1)
        for _ in 0..<2 {
            await connReceiver.stop()
            assertStopped(connReceiver)
        }
        XCTAssertEqual(connReceiver.activeConnectionCount, 0)
        let remaining = await connReceiver.batches.first { _ in true }
        XCTAssertNil(remaining, "stop must finish the batches stream")
    }

    func testConnectionCapAndIdleTimeoutEvictionGuardConfigValues() async throws {
        for (timeout, expected) in [
            (TimeInterval(10), 250_000_000), (0.2, 100_000_000), (0.05, 25_000_000), (0.001, 500_000),
            (.nan, 250_000_000), (.infinity, 250_000_000), (-.infinity, 500_000), (1e20, 250_000_000),
        ] { XCTAssertEqual(OTLPReceiver.idleTimerLeewayNanoseconds(for: timeout), expected) }
        for (input, expected) in [(-5.0, 0.001), (.nan, OTLPReceiver.defaultConnectionIdleTimeout), (.infinity, 3_600), (10_000, 3_600)] {
            XCTAssertEqual(OTLPReceiver.clampedIdleTimeout(input), expected)
        }
        XCTAssertEqual(OTLPReceiver.ephemeralForTesting(maxBodyBytes: .max, connectionIdleTimeout: .infinity).maxBufferedBytes, Int.max)

        try await T.withRunningReceiver(OTLPReceiver(endpoint: try LoopbackEndpoint(port: try T.freeLoopbackPort()), maxConcurrentConnections: 2, connectionIdleTimeout: 5)) { receiver, port in
            let first = try connectStalled(port: port), second = try connectStalled(port: port)
            defer { [first, second].forEach { Darwin.close($0) } }
            await waitForConnections(receiver, equals: 2)
            try await T.withSocket(port: port) { excess in
                _ = try? T.sendAll(T.httpRequest(port: port, headers: Self.contentLength(Self.emptyJSON), body: Self.emptyJSON), to: excess)
                XCTAssertTrue(T.readResponse(from: excess, timeoutMs: 1_000).isEmpty, "excess connection past cap must be rejected")
            }
            XCTAssertLessThanOrEqual(receiver.activeConnectionCount, 2)
            Darwin.shutdown(first, SHUT_RDWR)
            await T.waitUntil(timeout: 2) { receiver.activeConnectionCount < 2 }
            try await T.assertPostStatus(port: port, bodyData: T.jsonFixtureData, equals: 200)
        }
        try await T.withRunningReceiver(OTLPReceiver.ephemeralForTesting(connectionIdleTimeout: 0.2)) { receiver, port in
            let stalled = try connectStalled(port: port)
            defer { Darwin.close(stalled) }
            await waitForConnections(receiver, equals: 1)
            await waitForConnections(receiver, equals: 0)
            XCTAssertTrue(T.readResponse(from: stalled, timeoutMs: 500).isEmpty, "idle connection should be closed without a response")
        }
    }

    func testGzipBombExceedingMaxBodyBytesIsRejectedWith413() async throws {
        func forgingISIZE(_ gzip: Data) -> Data {
            var copy = gzip
            copy.replaceSubrange((copy.count - 4)..., with: [0x10, 0x00, 0x00, 0x00])
            return copy
        }
        try await T.withRunningReceiver(OTLPReceiver.ephemeralForTesting(maxBodyBytes: 1_024)) { _, port in
            let bombCompressed = try gzipRepeated(0x20, count: 32_768)
            let forgedLarge = forgingISIZE(try gzipRepeated(0x00, count: 4 * 1_024 * 1_024))
            let cumulativeBomb = try gzipRepeated(0x41, count: 600) + gzipRepeated(0x42, count: 600)
            XCTAssertTrue(bombCompressed.count < 1_024 && forgedLarge.count < 8_192)
            for bomb in [forgedLarge, cumulativeBomb] { assertGzipError(bomb, maxOutputBytes: 1_024, equals: .payloadTooLarge) }

            let exactPlaintext = Data(repeating: 0x41, count: 1_024)
            XCTAssertEqual(try OTLPGzipDecoder.decompress(T.gzipCompress(exactPlaintext), maxOutputBytes: 1_024), exactPlaintext)
            for payload in [bombCompressed, forgingISIZE(bombCompressed), cumulativeBomb] {
                try await T.assertPostStatus(port: port, bodyData: payload, headers: Self.gzipHeader, equals: 413)
            }
            try await T.assertPostStatus(port: port, contentType: Self.pbType, bodyData: T.nestedArrayAttributePayload(levels: 40), equals: 400)
        }
    }

    func testGzipSingleMultiMemberExcessiveMembersAndCorruptPayloads() async throws {
        let standardGzip = Data([
            0x1F, 0x8B, 0x08, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFF, 0x6D, 0x2E, 0x6A, 0x73, 0x6F, 0x6E, 0x00,
            0xAB, 0x56, 0x2A, 0x4A, 0x2D, 0xCE, 0x2F, 0x2D, 0x4A, 0x4E, 0xF5, 0x4D, 0x2D, 0x29, 0xCA, 0x4C, 0x2E,
            0x56, 0xB2, 0x8A, 0x8E, 0xAD, 0x05, 0x00, 0x34, 0x6F, 0x15, 0xAD, 0x16, 0x00, 0x00, 0x00,
        ])
        let fixture = T.jsonFixtureData, split = fixture.count / 2, compressed = try T.gzipCompress(fixture)
        let multiMember = try T.gzipCompress(Data(fixture[..<split])) + T.gzipCompress(Data(fixture[split...]))
        let exactTwo = try gzipRepeated(0x41, count: 600) + gzipRepeated(0x42, count: 424)
        let chunk = Data("hello-member".utf8), emptyMember = try T.gzipCompress(Data())
        func repeatEmpty(_ count: Int) -> Data { Data((0..<count).flatMap { _ in emptyMember }) }
        let atCap = repeatEmpty(OTLPGzipDecoder.maxMembers - 1) + compressed, overCap = repeatEmpty(OTLPGzipDecoder.maxMembers + 1)

        // Single-member gzip whose stream contains bytes matching its own CRC32 + ISIZE + gzip magic.
        let targetCRC32: UInt32 = 0x1234_5678, payloadLength = 64
        var prefix = Data()
        for v in [targetCRC32, UInt32(payloadLength)] { T.appendLE(v, to: &prefix) }
        prefix.append(contentsOf: [0x1F, 0x8B, 0x08, 0x00] + [UInt8](repeating: 0x41, count: payloadLength - 16))
        let forgedPlaintext = prefix + T.crc32Patch(for: prefix, targetCRC32: targetCRC32)
        XCTAssertTrue(forgedPlaintext.count == payloadLength && T.crc32(forgedPlaintext) == targetCRC32)

        // Multi-member gzip whose first member spans multiple 4 KiB chunks and ends mid-chunk.
        var lcg: UInt64 = 0x9E37_79B9_7F4A_7C15
        let padding = (0..<1_500).map { _ -> String in
            lcg = lcg &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return String(format: "%016llx", lcg)
        }.joined()
        let nowNanos = "\(Int(Date().timeIntervalSince1970 * 1_000_000_000))"
        func memberScope(_ resource: String, _ name: String, _ value: String) -> String {
            #"{"resource":\#(resource),"scopeMetrics":[{"metrics":[\#(T.jsonGauge(name, points: [T.jsonPoint(time: nowNanos, double: value)]))]}]}"#
        }
        let firstPart = Data(#"{"resourceMetrics":[\#(memberScope(T.jsonResource([T.jsonAttr("pad", string: padding)]), "custom.member.one", "11")),"#.utf8)
        let secondPart = Data("\(memberScope("{}", "custom.member.two", "22"))]}".utf8)
        let firstMember = try T.gzipCompress(firstPart), largeMulti = firstMember + (try T.gzipCompress(secondPart))
        XCTAssertTrue(firstMember.count > 8_192 && (firstMember.count - 18) % 4_096 != 0)

        for (input, limit, expected) in [
            (standardGzip, 1_024, Data(#"{"resourceMetrics":[]}"#.utf8)), (multiMember, 4_096, fixture),
            (exactTwo, 1_024, Data(repeating: 0x41, count: 600) + Data(repeating: 0x42, count: 424)),
            (try T.gzipCompress(chunk) + T.gzipCompress(chunk), 1_024, chunk + chunk), (atCap, 4_096, fixture),
            (T.storedGzipMember(forgedPlaintext), 1_024, forgedPlaintext), (largeMulti, 64 * 1_024, firstPart + secondPart),
        ] { XCTAssertEqual(try OTLPGzipDecoder.decompress(input, maxOutputBytes: limit), expected) }

        var badSecondCRC = multiMember, corrupted = compressed
        badSecondCRC[badSecondCRC.count - 6] ^= 0xFF
        corrupted[corrupted.count - 5] ^= 0xFF
        for (invalid, expected) in [(badSecondCRC, GzipError.invalid), (multiMember + Data([0x00, 0x01, 0x02]), .invalid), (overCap, .payloadTooLarge)] {
            assertGzipError(invalid, maxOutputBytes: 4_096, equals: expected)
        }

        let (receiver, port) = try await sharedRunningReceiver()
        for validGzip in [compressed, multiMember] { _ = try await assertJSONDelivered(receiver: receiver, port: port, bodyData: validGzip, headers: Self.gzipHeader) }
        for (badGzip, status) in [(corrupted, 400), (overCap, 413)] { try await T.assertPostStatus(port: port, bodyData: badGzip, headers: Self.gzipHeader, equals: status) }
        try await T.withRunningReceiver(OTLPReceiver.ephemeralForTesting()) { largeReceiver, largePort in
            let received = try await assertJSONDelivered(receiver: largeReceiver, port: largePort, bodyData: largeMulti, headers: Self.gzipHeader, expectedSamples: 2)
            XCTAssertEqual(Set(received.samples.map(\.series.metric.name.rawValue)), ["custom.member.one", "custom.member.two"])
        }
    }

    func testHTTP11KeepAliveAndPartialSuccessResponses() async throws {
        try await T.withRunningReceiver(OTLPReceiver.ephemeralForTesting(connectionIdleTimeout: 5)) { receiver, port in
            let batchesTask = T.nextBatches(from: receiver, count: 3)
            try await assertKeepAliveSequence(port: port, requests: [
                ("resp1", Self.contentLength(T.jsonFixtureData), T.jsonFixtureData, true, ["connection: keep-alive"]),
                ("resp2", ["Transfer-Encoding: chunked"], T.encodeChunked(T.jsonFixtureData, chunkSize: 64), true, ["connection: keep-alive"]),
                ("resp3", Self.contentLength(T.jsonFixtureData, close: true), T.jsonFixtureData, false, ["connection: close"]),
            ]) { if $0 { XCTAssertEqual(receiver.activeConnectionCount, 1) } }
            await waitForConnections(receiver, equals: 0)
            assertAsyncEqual([await batchesTask.value.count, receiver.healthBySource["otlp"]?.receivedBatches ?? -1], [3, 3])
        }

        struct ExportJSONResponse: Decodable {
            struct PartialSuccess: Decodable { let rejectedDataPoints: FlexibleInt<Int64>, errorMessage: String }
            let partialSuccess: PartialSuccess?
        }
        let (receiver, port) = try await sharedRunningReceiver()
        func postSingle(_ contentType: String, _ bodyData: Data) async throws -> (Data, Sample) {
            let (body, http, batch) = try await T.postAndReceive(receiver: receiver, port: port, contentType: contentType, bodyData: bodyData)
            XCTAssertTrue(http.value(forHTTPHeaderField: "Content-Type") == contentType && batch.samples.count == 1)
            return (body, try XCTUnwrap(batch.samples.first))
        }
        let cleanJSON = T.jsonMetricsData([T.jsonGauge("custom.clean.json", points: [T.jsonPoint(double: "1.5"), T.jsonPoint(time: T.ts(1), double: "0.0", flags: 1)])])
        let cleanPB = ProtobufTestWriter.request {
            $0.gaugeMetric("custom.clean.pb") {
                $0.dataPoint(double: 2.5)
                $0.dataPoint(double: 0.0, flags: 1)
            }
        }
        for (contentType, payload, expectedBody) in [("application/json", cleanJSON, Self.emptyJSON), (Self.pbType, cleanPB, Data())] {
            assertAsyncEqual(try await postSingle(contentType, payload).0, expectedBody)
        }
        let mixedJSON = T.jsonMetricsData([
            T.jsonGauge("custom.mixed.json", points: [T.jsonPoint(double: "4.25"), T.jsonPoint(time: T.ts(1), double: #""NaN""#), T.jsonPoint(time: T.ts(2), double: "0.0", flags: 1)]),
            T.jsonUnsupported("custom.hist.json", kind: "histogram", points: [T.jsonHistPoint(count: "2", sum: 8), T.jsonHistPoint(time: T.ts(1), count: "1", sum: 4)]),
        ])
        let mixedPB = ProtobufTestWriter.request { sm in
            sm.gaugeMetric("custom.mixed.pb") {
                $0.dataPoint(double: 8.75)
                $0.dataPoint(double: .infinity)
                $0.dataPoint(double: 0.0, flags: 1)
            }
            sm.unsupportedMetric("custom.hist.pb", field: 9, temporality: 2, pointTimes: [T.tsNanos(0), T.tsNanos(1)])
            sm.sumMetric("custom.no.temp.pb", temporality: nil, monotonic: true) { $0.dataPoint(int: 3) }
        }
        let (mixedJSONBody, jsonSample) = try await postSingle("application/json", mixedJSON)
        let jsonPartial = try XCTUnwrap(try JSONDecoder().decode(ExportJSONResponse.self, from: mixedJSONBody).partialSuccess)
        XCTAssertTrue(jsonPartial.rejectedDataPoints.value == 3 && !jsonPartial.errorMessage.isEmpty && jsonSample.value == .scalar(4.25))
        let (mixedPBBody, pbSample) = try await postSingle(Self.pbType, mixedPB)
        try T.assertProtobufPartialSuccess(mixedPBBody, rejected: 4)
        XCTAssertEqual(pbSample.value, .scalar(8.75))
    }

    func testHTTPFramingChunkedExpectStrictRFC9112AndMaxBodyCap() async throws {
        let (receiver, port) = try await sharedRunningReceiver()
        _ = try await assertJSONDelivered(receiver: receiver, port: port)
        try await T.assertPostStatus(port: port, bodyData: Data("{not json".utf8), equals: 400)
        for (headers, body) in [
            (["Transfer-Encoding: chunked", "Connection: close"], T.encodeChunked(T.jsonFixtureData, chunkSize: 37)),
            (["Content-Encoding: gzip", "Transfer-Encoding: chunked", "Connection: close"], T.encodeChunked(try T.gzipCompress(T.jsonFixtureData), chunkSize: 19)),
        ] {
            let batchTask = T.nextBatch(from: receiver)
            try assertRawStatus(port: port, headers: headers, body: body, status: "200 OK")
            let received = await batchTask.value
            XCTAssertEqual(try XCTUnwrap(received).samples.count, 3)
        }
        let continueBatch = T.nextBatch(from: receiver)
        try await T.withSocket(port: port) { client in
            XCTAssertEqual(try T.sendOnSocket(client, port: port, headers: ["Content-Length: \(T.jsonFixtureData.count)", "Expect: 100-Continue", "Connection: close"], timeoutMs: 800), "HTTP/1.1 100 Continue\r\n\r\n")
            try T.sendAll(T.jsonFixtureData, to: client)
            T.assertHTTPResponse(T.readResponse(from: client, timeoutMs: 2_000), status: "200 OK")
        }
        assertAsyncEqual(await continueBatch.value?.samples.count, 3)

        // Malformed headers, framing, Expect, oversized bodies & wrong methods.
        let badHeaderSets = [
            ["MalformedHeaderLine", "Content-Length: 2"], ["Content-Length : 2"], ["X-Custom\t: value", "Content-Length: 2"],
            [" X-Custom: value", "Content-Length: 2"], ["Content-Length: +2"], ["Content-Length: -1"],
            ["Content-Length: 2a"], ["Content-Length: 2", "Content-Length: 2"],
        ]
        for (headers, body, status) in badHeaderSets.map({ ($0, Self.emptyJSON, "400 Bad Request") }) + [
            (["Transfer-Encoding: chunked", "Content-Length: 5"], Data("0\r\n\r\n".utf8), "400 Bad Request"),
            (["Transfer-Encoding: chunked"], Data("ZZ\r\n{}\r\n0\r\n\r\n".utf8), "400 Bad Request"),
            (["Expect: unknown-expectation", "Content-Length: 2", "Connection: close"], Self.emptyJSON, "417 Expectation Failed"),
            (["Expect: 100-continue, unknown-expectation", "Content-Length: 2", "Connection: close"], Self.emptyJSON, "417 Expectation Failed"),
            (["Expect: ", "Content-Length: 2", "Connection: close"], Self.emptyJSON, "417 Expectation Failed"),
            (["Transfer-Encoding: chunked"], T.encodeChunked(Data(repeating: 0x20, count: 3_000), chunkSize: 512), "413 Payload Too Large"),
            (["Content-Length: 99999", "Expect: 100-continue"], Data(), "413 Payload Too Large"),
        ] { try assertRawStatus(port: port, headers: headers, body: body, status: status) }
        try assertRawStatus(port: port, method: "GET", contentType: nil, status: "405 Method Not Allowed", responseHeaders: ["allow: post\r\n"])

        let hostHeader = "Host: 127.0.0.1:\(port)\r\n", validHeaders = "\(hostHeader)Content-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
        let badRequestLines = [
            "POST /v1/metrics", "POST  /v1/metrics HTTP/1.1", "POST /v1/metrics  HTTP/1.1",
            " POST /v1/metrics HTTP/1.1", "POST /v1/metrics HTTP/1.1 ", "POST /v1/metrics HTTP/1.1 EXTRA",
            "POST /v1/metrics HTTP/2.0", "POST /v1/metrics HTTP/1.2", "POST /v1/metrics http/1.1", "POST /v1/metrics FOO",
        ]
        for (req, status, label) in badRequestLines.map({ ("\($0)\r\n\(validHeaders)", "400 Bad Request", $0) }) + [
            ("POST ?/v1/metrics HTTP/1.1\r\n\(validHeaders)", "404 Not Found", ""),
            ("POST /v1/metrics HTTP/1.1\r\n\(hostHeader)Content-Type: ;application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}", "415 Unsupported Media Type", ""),
            ("POST /v1/metrics HTTP/1.0\r\n\(hostHeader)Content-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", "400 Bad Request", ""),
            ("POST /v1/metrics HTTP/1.0\r\n\(validHeaders)", "200 OK", ""),
        ] { T.assertHTTPResponse(try T.sendRaw(Data(req.utf8), port: port), status: status, label: label) }

        let capped = OTLPReceiver.ephemeralForTesting(maxBodyBytes: .max)
        XCTAssertTrue(capped.maxBodyBytes == OTLPReceiver.maxAllowedBodyBytes && capped.maxBodyBytes <= Int.max / 2 - 2)
        try await T.withRunningReceiver(capped) { _, cappedPort in
            try assertRawStatus(port: cappedPort, headers: ["Transfer-Encoding: chunked"], body: Data("7fffffffffffffff\r\n".utf8), status: "413 Payload Too Large")
        }
        let chunkHeaders = "POST /v1/metrics HTTP/1.1\r\nHost: 127.0.0.1:4318\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n"
        for (chunkLine, trailing, maxBodyBytes, expect413) in [
            ("7fffffffffffffff", "", Int.max, false), ("7fffffffffffffff", "{}\r\n", .max, false),
            ("7ffffffffffffffe", "{}\r\n", .max - 1, false), ("7fffffffffffffff", "{}\r\n", .max - 1, true),
        ] {
            var buffer = ConnectionBuffer(data: Data("\(chunkHeaders)\(chunkLine)\r\n\(trailing)".utf8))
            switch OTLPHTTPParser.parse(&buffer, maxBodyBytes: maxBodyBytes) {
            case .incomplete where !expect413: break
            case .errorResponse(let responseData) where expect413: T.assertHTTPResponse(String(decoding: responseData, as: UTF8.self), status: "413 Payload Too Large")
            default: XCTFail("unexpected parse result for \(chunkLine) / \(maxBodyBytes)")
            }
        }
    }

    func testKeepAliveConnectionBufferReleasesCapacityAfterLargeRequest() throws {
        var buffer = ConnectionBuffer()
        let largeBody = Data(repeating: 0x20, count: ConnectionBuffer.maxRetainedCapacity + 16_384)
        let largeRequest = T.httpRequest(port: 0, headers: Self.contentLength(largeBody), body: largeBody)
        let smallRequest = T.httpRequest(port: 0, headers: Self.contentLength(Self.emptyJSON), body: Self.emptyJSON)
        func base() -> UnsafeRawPointer? { buffer.data.withUnsafeBytes(\.baseAddress) }
        func allocBytes() -> Int { buffer.data.withUnsafeBytes { malloc_size($0.baseAddress) } }
        func parseNext(_ label: String) throws -> OTLPHTTPRequest {
            guard case .request(let req) = OTLPHTTPParser.parse(&buffer, maxBodyBytes: largeBody.count) else {
                XCTFail("expected \(label)")
                throw OTLPReceiverError.notReady
            }
            return req
        }
        func verifyCompactSmall(_ label: String, previousBase: UnsafeRawPointer?) throws {
            XCTAssertTrue(allocBytes() < ConnectionBuffer.maxRetainedCapacity && base() != previousBase)
            let parsed = try parseNext(label)
            XCTAssertEqual(parsed.rawBody, Self.emptyJSON)
            buffer.consume(parsed.consumedBytes)
            XCTAssertTrue(buffer.data.isEmpty)
        }
        buffer.data.append(largeRequest)
        let largeBase = base()
        XCTAssertGreaterThan(allocBytes(), ConnectionBuffer.maxRetainedCapacity)
        let parsedLarge = try parseNext("valid large keep-alive request")
        XCTAssertTrue(parsedLarge.wantsKeepAlive && parsedLarge.consumedBytes == largeRequest.count)
        buffer.consume(parsedLarge.consumedBytes)
        XCTAssertTrue(buffer.data.isEmpty && buffer.headerSearchOffset == 0 && buffer.headerRange == nil && !buffer.sentContinue)
        buffer.data.append(smallRequest)
        try verifyCompactSmall("follow-up small request", previousBase: largeBase)
        buffer.data.append(largeRequest + smallRequest)
        let pipelinedBase = base()
        buffer.consume(try parseNext("first pipelined request").consumedBytes)
        XCTAssertEqual([buffer.data.count, buffer.data.startIndex], [smallRequest.count, 0])
        try verifyCompactSmall("second pipelined request", previousBase: pipelinedBase)
    }

    func testRecoverAfterWakeSkipsPermanentOrNonFailedStatesAndRebindsTransientFailure() async throws {
        for (issue, expected) in [
            (OTLPListenerIssue.addressInUse, false), (.permissionDenied, false),
            (.networkDown, true), (.addressUnavailable, true), (.other("wake reset"), true),
        ] { XCTAssertEqual(OTLPReceiver.isRecoverableAfterWake(issue), expected) }

        func assertNoWakeRecovery(_ target: OTLPReceiver, state: OTLPListenerState, _ message: String) async {
            let recovered = await target.recoverAfterWake()
            XCTAssertFalse(recovered, message)
            XCTAssertEqual(target.listenerState, state)
        }

        let conflictReceiver = try await startConflictingReceiver()
        await assertNoWakeRecovery(conflictReceiver, state: .failed(.addressInUse), ".addressInUse must not retry on wake")
        await conflictReceiver.stop()

        let port = try T.freeLoopbackPort(), receiver = OTLPReceiver(port: port)
        await assertNoWakeRecovery(receiver, state: .stopped, "unstarted receiver must not bind on wake")
        assertAsyncEqual(try await T.startReady(receiver), port)
        for (simulated, expected, message) in [
            (nil as OTLPListenerState?, OTLPListenerState.listening(port: port), "healthy listening receiver must not rebind on wake"),
            (.failed(.permissionDenied), .failed(.permissionDenied), ".permissionDenied must not retry on wake"),
        ] {
            if let simulated { receiver.simulateListenerStateForTesting(simulated) }
            await assertNoWakeRecovery(receiver, state: expected, message)
        }
        receiver.simulateListenerStateForTesting(.failed(.networkDown))
        let recovered = await receiver.recoverAfterWake()
        XCTAssertTrue(recovered, "transient .networkDown failure must rebind once on wake")
        assertAsyncEqual(try await receiver.waitUntilReady(timeout: 2), port)
        assertListening(receiver, port: port)
        _ = try await assertJSONDelivered(receiver: receiver, port: port)
        await receiver.stop()
        await assertNoWakeRecovery(receiver, state: .stopped, "stopped receiver must never restart on wake")

        // Non-finite and non-positive waitUntilReady timeouts fail immediately with .notReady.
        let idle = OTLPReceiver.ephemeralForTesting()
        for badTimeout in [TimeInterval.nan, .infinity, -.infinity, 0, -1] {
            let started = Date()
            await assertAsyncThrows("timeout \(badTimeout) must fail immediately", { _ = try await idle.waitUntilReady(timeout: badTimeout) }) {
                XCTAssertEqual($0 as? OTLPReceiverError, .notReady)
            }
            XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        }

        // Concurrent stop() during recoverAfterWake() still awaits listener termination before returning.
        let racePort = try T.freeLoopbackPort(), racing = OTLPReceiver(port: racePort)
        assertAsyncEqual(try await T.startReady(racing), racePort)
        racing.simulateListenerStateForTesting(.failed(.networkDown))
        let stopTaskBox = OSAllocatedUnfairLock<Task<Bool, Never>?>(initialState: nil)
        let stopTransitioned = DispatchSemaphore(value: 0)
        racing.onListenerStateChange = { state in
            if state == .stopped {
                stopTransitioned.signal()
                return
            }
            guard state == .starting else { return }
            let task = Task.detached {
                await racing.stop()
                guard let fd = try? T.loopbackSocket(port: racePort, bind: true) else { return false }
                Darwin.close(fd)
                return true
            }
            stopTaskBox.withLock { $0 = task }
            XCTAssertEqual(stopTransitioned.wait(timeout: .now() + 2), .success, "stop() must enter .stopped transition deterministically")
        }
        let raceRecovered = await racing.recoverAfterWake()
        XCTAssertFalse(raceRecovered)
        let stopTask = try XCTUnwrap(stopTaskBox.withLock { $0 })
        let portFreedOnStopReturn = await stopTask.value
        XCTAssertTrue(portFreedOnStopReturn, "stop() must await in-flight recoverAfterWake() listener termination before returning")
        assertStopped(racing)
    }

    func testOneByteAndSplitBoundaryTCPFramingForCRLFChunkedAndExpectContinue() async throws {
        // 1. Feed Content-Length, chunked (with trailers), and Expect: 100-continue requests 1 byte at a time.
        func parseByteByByte(_ raw: Data, expectContinueCount: Int = 0) throws -> OTLPHTTPRequest {
            var buffer = ConnectionBuffer(), continueCount = 0
            for index in raw.indices {
                buffer.data.append(raw[index])
                switch OTLPHTTPParser.parse(&buffer, maxBodyBytes: 4_096) {
                case .incomplete:
                    XCTAssertNotEqual(index, raw.index(before: raw.endIndex), "final byte must complete request")
                case .sendContinue:
                    continueCount += 1
                    XCTAssertNotEqual(index, raw.index(before: raw.endIndex))
                case .request(let parsed):
                    XCTAssertEqual(index, raw.index(before: raw.endIndex), "request completed prematurely at byte \(index)")
                    XCTAssertEqual(continueCount, expectContinueCount)
                    XCTAssertEqual(buffer.headerParseCount, 1, "incremental parser must parse headers exactly once")
                    return parsed
                case .errorResponse(let err):
                    XCTFail("unexpected error response at byte \(index): \(String(decoding: err, as: UTF8.self))")
                    throw OTLPReceiverError.notReady
                }
            }
            throw OTLPReceiverError.notReady
        }

        let body = T.jsonFixtureData
        let clReq = T.httpRequest(port: 0, headers: Self.contentLength(body, close: true), body: body)
        let parsedCL = try parseByteByByte(clReq)
        XCTAssertEqual(parsedCL.rawBody, body)

        let chunkedBody = T.encodeChunked(body, chunkSize: 17)
        let chunkedWithTrailer = chunkedBody.dropLast(2) + Data("X-Trailer: ok\r\n\r\n".utf8)
        let chunkedReq = T.httpRequest(port: 0, headers: ["Transfer-Encoding: chunked", "Connection: close"], body: chunkedWithTrailer)
        let parsedChunked = try parseByteByByte(chunkedReq)
        XCTAssertEqual(parsedChunked.rawBody, body)

        let expectReq = T.httpRequest(port: 0, headers: ["Content-Length: \(body.count)", "Expect: 100-continue", "Connection: close"], body: body)
        let parsedExpect = try parseByteByByte(expectReq, expectContinueCount: 1)
        XCTAssertEqual(parsedExpect.rawBody, body)

        // 2. Live loopback TCP socket with writes split right across `\r\n\r\n`, chunk boundaries, and `Expect: 100-continue`.
        let (receiver, port) = try await sharedRunningReceiver()
        func sendSplit(_ segments: [Data], on fd: Int32) async throws {
            for (offset, segment) in segments.enumerated() {
                try T.sendAll(segment, to: fd)
                if offset + 1 < segments.count { try await Task.sleep(for: .milliseconds(5)) }
            }
        }

        // Split right inside header `\r\n\r\n` delimiter and body.
        let crlfHeader = Data("POST /v1/metrics HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        let crlfBatch = T.nextBatch(from: receiver)
        try await T.withSocket(port: port) { client in
            try await sendSplit([
                crlfHeader.dropLast(3), crlfHeader.suffix(3).prefix(2), crlfHeader.suffix(1),
                body.prefix(1), body.dropFirst(1).prefix(11), body.dropFirst(12),
            ], on: client)
            T.assertHTTPResponse(T.readResponse(from: client, timeoutMs: 2_000), status: "200 OK")
        }
        assertAsyncEqual(await crlfBatch.value?.samples.count, 3)

        // Split across chunk-size line, chunk CRLF, and final `0\r\n\r\n`.
        let chunkHeader = Data("POST /v1/metrics HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n".utf8)
        let c1 = body.prefix(13), c2 = body.dropFirst(13)
        let chunkBatch = T.nextBatch(from: receiver)
        try await T.withSocket(port: port) { client in
            try await sendSplit([
                chunkHeader,
                Data("\(String(c1.count, radix: 16))\r".utf8), Data("\n".utf8),
                c1.prefix(5), c1.dropFirst(5) + Data("\r".utf8), Data("\n".utf8),
                Data("\(String(c2.count, radix: 16))\r\n".utf8), c2, Data("\r\n0\r".utf8), Data("\n\r".utf8), Data("\n".utf8),
            ], on: client)
            T.assertHTTPResponse(T.readResponse(from: client, timeoutMs: 2_000), status: "200 OK")
        }
        assertAsyncEqual(await chunkBatch.value?.samples.count, 3)

        // Split `Expect: 100-continue` header across `\r\n\r\n`, await 100 Continue, then send split body.
        let expectHeader = Data("POST /v1/metrics HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nExpect: 100-continue\r\nConnection: close\r\n\r\n".utf8)
        let expectBatch = T.nextBatch(from: receiver)
        try await T.withSocket(port: port) { client in
            try await sendSplit([expectHeader.dropLast(2), expectHeader.suffix(2).prefix(1), expectHeader.suffix(1)], on: client)
            XCTAssertEqual(T.readResponse(from: client, timeoutMs: 800, singleResponse: true), "HTTP/1.1 100 Continue\r\n\r\n")
            try await sendSplit([body.prefix(1), body.dropFirst(1)], on: client)
            T.assertHTTPResponse(T.readResponse(from: client, timeoutMs: 2_000), status: "200 OK")
        }
        assertAsyncEqual(await expectBatch.value?.samples.count, 3)
    }

    func testDeinitCleansUpStartedListenerConnectionsAndBatchesStream() async throws {
        let port = try T.freeLoopbackPort()
        var receiver: OTLPReceiver? = OTLPReceiver(port: port, connectionIdleTimeout: 10)
        weak var weakReceiver = receiver
        let stream = try XCTUnwrap(receiver?.batches)
        _ = try await T.startReady(try XCTUnwrap(receiver))
        let stalled = try connectStalled(port: port)
        defer { Darwin.close(stalled) }
        await waitForConnections(try XCTUnwrap(receiver), equals: 1)

        let consumer = Task { await stream.first { _ in true } }
        try await Task.sleep(for: .milliseconds(25))

        receiver = nil
        XCTAssertNil(weakReceiver, "started OTLPReceiver must deallocate without retain cycles")

        let received = await consumer.value
        XCTAssertNil(received, "deinit must finish the batches AsyncStream")
        XCTAssertTrue(T.readResponse(from: stalled, timeoutMs: 500).isEmpty, "deinit must cancel active connections")

        // Dropping a started listener must release the port so a fresh receiver can bind immediately.
        try await T.withRunningReceiver(OTLPReceiver(port: port)) { replacement, bound in
            XCTAssertEqual(bound, port)
            assertListening(replacement, port: port)
        }
    }

    func testIncrementalParserPipeliningCursorReuseAndIncrementalBounds() throws {
        let bodyA = Data(#"{"resourceMetrics":[{"scopeMetrics":[]}]}"#.utf8)
        let bodyB = Data(#"{"resourceMetrics":[]}"#.utf8)
        let req1 = T.httpRequest(port: 0, headers: Self.contentLength(bodyA), body: bodyA)
        let req2 = T.httpRequest(port: 0, headers: ["Transfer-Encoding: chunked"], body: T.encodeChunked(bodyB, chunkSize: 7))
        let req3 = T.httpRequest(port: 0, headers: Self.contentLength(Self.emptyJSON, close: true), body: Self.emptyJSON)

        // 1. Pipelined keep-alive requests inside maxRetainedCapacity advance readOffset without reallocating data.
        var buffer = ConnectionBuffer(data: req1 + req2 + req3)
        let initialBase = buffer.data.withUnsafeBytes(\.baseAddress)
        let expectedBodies = [bodyA, bodyB, Self.emptyJSON]
        for (idx, expected) in expectedBodies.enumerated() {
            guard case .request(let parsed) = OTLPHTTPParser.parse(&buffer, maxBodyBytes: 4_096) else {
                return XCTFail("expected pipelined request \(idx)")
            }
            XCTAssertEqual(parsed.rawBody, expected)
            XCTAssertEqual(parsed.wantsKeepAlive, idx < 2)
            XCTAssertEqual(buffer.headerParseCount, idx + 1)
            buffer.consume(parsed.consumedBytes)
            if idx < 2 {
                XCTAssertEqual(buffer.data.withUnsafeBytes(\.baseAddress), initialBase, "pipelined consume must advance cursor without reallocating")
                XCTAssertGreaterThan(buffer.readOffset, 0)
            } else {
                XCTAssertTrue(buffer.isEmpty && buffer.readOffset == 0)
            }
        }

        // 2. Incremental chunked body with chunk extensions, multi-line trailers, and 1-byte arrival parses headers once.
        let chunkedExtBody = Data("4;ext=foo\r\n{\"a\"\r\n3 ;bar=baz\r\n:1}\r\n0\r\nX-One: 1\r\nX-Two: 2\r\n\r\n".utf8)
        let chunkedExtReq = T.httpRequest(port: 0, headers: ["Transfer-Encoding: chunked"], body: chunkedExtBody)
        var incBuf = ConnectionBuffer()
        var parsedExt: OTLPHTTPRequest?
        for byte in chunkedExtReq {
            incBuf.data.append(byte)
            switch OTLPHTTPParser.parse(&incBuf, maxBodyBytes: 64) {
            case .incomplete: break
            case .request(let req): parsedExt = req
            default: XCTFail("unexpected parse result")
            }
        }
        XCTAssertEqual(parsedExt?.rawBody, Data(#"{"a":1}"#.utf8))
        XCTAssertEqual(incBuf.headerParseCount, 1)

        // 3. Incremental oversized header (> maxHeaderBytes), chunked body (> maxBodyBytes), chunk line, and trailer rejection.
        var oversizedHeader = ConnectionBuffer()
        let chunkOfA = Data(repeating: 0x41, count: 4_096)
        for step in 0..<5 {
            oversizedHeader.data.append(step == 0 ? Data("POST /v1/metrics HTTP/1.1\r\nX-Pad: ".utf8) + chunkOfA : chunkOfA)
            let result = OTLPHTTPParser.parse(&oversizedHeader, maxBodyBytes: 1_024)
            if oversizedHeader.unreadCount <= OTLPHTTPParser.maxHeaderBytes {
                guard case .incomplete = result else { return XCTFail("expected .incomplete at \(oversizedHeader.unreadCount) bytes") }
            } else {
                guard case .errorResponse(let err) = result else { return XCTFail("expected 431 errorResponse") }
                T.assertHTTPResponse(String(decoding: err, as: UTF8.self), status: "431 Request Header Fields Too Large")
                break
            }
        }

        let chunkHeader = Data("POST /v1/metrics HTTP/1.1\r\nHost: 127.0.0.1:4318\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        var oversizedChunked = ConnectionBuffer(data: chunkHeader + Data("8\r\n12345678\r\n".utf8))
        guard case .incomplete = OTLPHTTPParser.parse(&oversizedChunked, maxBodyBytes: 10) else {
            return XCTFail("first 8-byte chunk must be incomplete under 10-byte cap")
        }
        XCTAssertEqual(oversizedChunked.headerParseCount, 1)
        oversizedChunked.data.append(Data("4\r\n1234\r\n0\r\n\r\n".utf8))
        guard case .errorResponse(let tooLargeErr) = OTLPHTTPParser.parse(&oversizedChunked, maxBodyBytes: 10) else {
            return XCTFail("cumulative 12-byte chunked body must fail with 413")
        }
        T.assertHTTPResponse(String(decoding: tooLargeErr, as: UTF8.self), status: "413 Payload Too Large")
        XCTAssertEqual(oversizedChunked.headerParseCount, 1)

        var badChunkCRLF = ConnectionBuffer(data: chunkHeader + Data("2\r\n{}XX".utf8))
        guard case .errorResponse(let badCRLF) = OTLPHTTPParser.parse(&badChunkCRLF, maxBodyBytes: 64) else {
            return XCTFail("missing chunk trailing CRLF must fail with 400")
        }
        T.assertHTTPResponse(String(decoding: badCRLF, as: UTF8.self), status: "400 Bad Request")

        var oversizedTrailer = ConnectionBuffer(data: chunkHeader + Data("0\r\nX-T: ".utf8) + Data(repeating: 0x42, count: OTLPHTTPParser.maxHeaderBytes + 16))
        guard case .errorResponse(let badTrailer) = OTLPHTTPParser.parse(&oversizedTrailer, maxBodyBytes: 64) else {
            return XCTFail("oversized trailer must fail with 400")
        }
        T.assertHTTPResponse(String(decoding: badTrailer, as: UTF8.self), status: "400 Bad Request")
    }

    func testDNSRebindingHostAndBrowserCSRFHeadersAreRejectedWith403() async throws {
        // Pure Host allowlist verification.
        for allowed in ["127.0.0.1", "127.0.0.1:4318", "localhost", "LOCALHOST", "LocalHost:4318", "[::1]", "[::1]:4318"] {
            XCTAssertTrue(OTLPHTTPParser.isAllowedLoopbackHost(allowed), "expected allowed Host '\(allowed)'")
        }
        for rejected in [
            "", "evil.com", "attacker.com:4318", "127.0.0.1.evil.com", "localhost.evil.com:4318",
            "127.0.0.2", "::1", "[::1]:", "127.0.0.1:", "127.0.0.1:99999", "127.0.0.1:abc", "[::1]extra",
        ] {
            XCTAssertFalse(OTLPHTTPParser.isAllowedLoopbackHost(rejected), "expected rejected Host '\(rejected)'")
        }

        let (_, port) = try await sharedRunningReceiver()
        func rawPost(version: String = "HTTP/1.1", extraHeaders: [String]) -> Data {
            let lines = ["POST /v1/metrics \(version)"] + extraHeaders + [
                "Content-Type: application/json", "Content-Length: 2", "Connection: close", "", "",
            ]
            return Data(lines.joined(separator: "\r\n").utf8) + Self.emptyJSON
        }

        // Valid loopback Host variants succeed; HTTP/1.0 without Host is also permitted.
        for (version, headers, label) in [
            ("HTTP/1.1", ["Host: 127.0.0.1:\(port)"], "ipv4-port"),
            ("HTTP/1.1", ["Host: LOCALHOST:\(port)"], "localhost-upper"),
            ("HTTP/1.1", ["Host: [::1]:\(port)"], "ipv6-loopback"),
            ("HTTP/1.0", [], "http10-no-host"),
        ] {
            T.assertHTTPResponse(try T.sendRaw(rawPost(version: version, extraHeaders: headers), port: port), status: "200 OK", label: label)
        }

        // DNS rebinding hosts and browser Origin / Sec-Fetch-Site headers are rejected with 403 Forbidden.
        for (headers, label) in [
            (["Host: evil.com"], "evil-host"),
            (["Host: attacker.com:\(port)"], "attacker-host-port"),
            (["Host: 127.0.0.1.attacker.com"], "subdomain-spoof"),
            (["Host: 127.0.0.1:99999"], "invalid-port"),
            (["Host: 127.0.0.1:\(port)", "Origin: https://evil.com"], "origin-header"),
            (["Host: 127.0.0.1:\(port)", "Origin: null"], "origin-null"),
            (["Host: 127.0.0.1:\(port)", "Sec-Fetch-Site: cross-site"], "sec-fetch-site"),
            (["Host: 127.0.0.1:\(port)", "Sec-Fetch-Site: same-origin"], "sec-fetch-site-same-origin"),
        ] {
            T.assertHTTPResponse(try T.sendRaw(rawPost(extraHeaders: headers), port: port), status: "403 Forbidden", label: label)
        }

        // HTTP/1.1 missing Host or duplicate Host is rejected with 400 Bad Request.
        T.assertHTTPResponse(try T.sendRaw(rawPost(extraHeaders: []), port: port), status: "400 Bad Request", label: "missing-host-http11")
        T.assertHTTPResponse(try T.sendRaw(rawPost(extraHeaders: ["Host: 127.0.0.1:\(port)", "Host: localhost:\(port)"]), port: port), status: "400 Bad Request", label: "duplicate-host")
    }

    func testSlowlorisTrickleIsDisconnectedByPerRequestTotalDeadline() async throws {
        // Idle timeout (5s) is much longer than request total deadline (0.25s).
        try await T.withRunningReceiver(OTLPReceiver.ephemeralForTesting(connectionIdleTimeout: 5, requestTimeout: 0.25)) { receiver, port in
            let client = try T.loopbackSocket(port: port)
            defer { Darwin.close(client) }
            try T.sendAll(Data("POST /v1/metrics HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n".utf8), to: client)
            await waitForConnections(receiver, equals: 1)

            // Trickle 1 byte every 40ms so the idle timer keeps resetting, but the non-resetting request deadline must fire.
            let trickleTask = Task {
                for _ in 0..<25 {
                    try? await Task.sleep(for: .milliseconds(40))
                    if (try? T.sendAll(Data("X".utf8), to: client)) == nil { break }
                }
            }
            await waitForConnections(receiver, equals: 0)
            trickleTask.cancel()
            _ = await trickleTask.value

            // Fast keep-alive requests still succeed back-to-back because each completed request resets the deadline.
            try await assertKeepAliveSequence(port: port, requests: [
                ("fast-1", Self.contentLength(Self.emptyJSON), Self.emptyJSON, true, ["connection: keep-alive"]),
                ("fast-2", Self.contentLength(Self.emptyJSON, close: true), Self.emptyJSON, false, ["connection: close"]),
            ])
        }
    }

    func testRateLimiterReturns429WhenBurstExceededAndRecoversAfterRefill() async throws {
        try await T.withRunningReceiver(OTLPReceiver.ephemeralForTesting(rateLimitBurst: 2, rateLimitPerSecond: 10)) { _, port in
            for idx in 0..<2 {
                let (_, http) = try await T.post(port: port, bodyData: Self.emptyJSON)
                XCTAssertEqual(http.statusCode, 200, "request \(idx) within burst must succeed")
            }
            let (_, limited) = try await T.post(port: port, bodyData: Self.emptyJSON)
            XCTAssertEqual(limited.statusCode, 429, "request exceeding token-bucket burst must return 429")
            XCTAssertNotNil(limited.value(forHTTPHeaderField: "Retry-After"))

            // At 10 tokens/sec, 200ms refills 2 tokens so a follow-up request succeeds.
            try await Task.sleep(for: .milliseconds(200))
            let (_, recovered) = try await T.post(port: port, bodyData: Self.emptyJSON)
            XCTAssertEqual(recovered.statusCode, 200, "request after token refill must succeed")
        }
    }
}
