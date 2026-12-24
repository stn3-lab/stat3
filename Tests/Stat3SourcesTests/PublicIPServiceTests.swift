import Foundation
import os
import Stat3Model
import XCTest
@testable import Stat3Sources

/// The parser is pure, so the lookup's only testable half never touches the network.
final class PublicIPServiceTests: XCTestCase {
    private static let declaredEndpoints = Set(["https://ipv4.icanhazip.com", "https://ipv6.icanhazip.com"])

    private func withStubService(
        timeout: TimeInterval = 1,
        configure: @Sendable (inout StubPublicIPProtocol.State) -> Void = { _ in },
        _ body: (PublicIPService) async throws -> Void
    ) async rethrows {
        StubPublicIPProtocol.reset()
        StubPublicIPProtocol.configure(configure)
        defer { StubPublicIPProtocol.reset() }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubPublicIPProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        try await body(PublicIPService(session: session, timeout: timeout))
    }

    private func fetchStub(
        timeout: TimeInterval = 1,
        configure: @Sendable (inout StubPublicIPProtocol.State) -> Void = { _ in }
    ) async -> (addresses: PublicIPAddresses, requests: [String]) {
        var result: (PublicIPAddresses, [String]) = (PublicIPAddresses(), [])
        await withStubService(timeout: timeout, configure: configure) { service in
            result = (await service.fetch(), StubPublicIPProtocol.requests.map(\.absoluteString))
        }
        return result
    }

    private func assertDeclaredEndpoints(_ recorded: [String], message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(recorded.count, 2, message, file: file, line: line)
        XCTAssertEqual(Set(recorded), Self.declaredEndpoints, file: file, line: line)
    }

    func testFetchUsesOnlyTheTwoDeclaredEndpoints() async {
        XCTAssertEqual(PublicIPService.ipv4Endpoint.absoluteString, "https://ipv4.icanhazip.com")
        XCTAssertEqual(PublicIPService.ipv6Endpoint.absoluteString, "https://ipv6.icanhazip.com")
        XCTAssertEqual(PublicIPService.ipv4Endpoint.scheme, "https")
        XCTAssertEqual(PublicIPService.ipv6Endpoint.scheme, "https")

        let (addresses, recorded) = await fetchStub()
        assertDeclaredEndpoints(recorded)
        XCTAssertEqual(addresses.ipv4, "203.0.113.4")
        XCTAssertEqual(addresses.ipv6, "2001:db8::4")
    }

    func testARedirectNeverLeavesTheDeclaredEndpoints() async {
        let (addresses, recorded) = await fetchStub(timeout: 0.15) { $0.redirectIPv4 = true }
        assertDeclaredEndpoints(recorded, message: "a redirect must not create a third request")
        XCTAssertFalse(recorded.contains { $0.contains("example.invalid") })
        XCTAssertNil(addresses.ipv4, "a redirected endpoint must not return a third-party body")
        XCTAssertEqual(addresses.ipv6, "2001:db8::4")
    }

    func testPlainTextTraceAndCRLFBodiesParseCleanly() async {
        XCTAssertEqual(PublicIPService.parseAddress("\n  203.0.113.9 \n"), "203.0.113.9")
        XCTAssertEqual(PublicIPService.parseAddress("2001:db8::9\n"), "2001:db8::9")
        XCTAssertEqual(PublicIPService.parseAddress("fl=123\nh=example.com\nip=198.51.100.7\nts=1700000000\n"), "198.51.100.7")
        XCTAssertEqual(PublicIPService.parseAddress("203.0.113.9\r\n", expectedFamily: .ipv4), "203.0.113.9")
        XCTAssertEqual(PublicIPService.parseAddress("  2001:db8::9 \r\n", expectedFamily: .ipv6), "2001:db8::9")
        XCTAssertEqual(PublicIPService.parseAddress("fl=1\r\nip=198.51.100.7\r\nts=1700000000\r\n", expectedFamily: .ipv4), "198.51.100.7")

        let (addresses, _) = await fetchStub {
            $0.ipv4Body = "203.0.113.4\r\n"
            $0.ipv6Body = "2001:db8::4\r\n"
        }
        XCTAssertEqual(addresses.ipv4, "203.0.113.4")
        XCTAssertEqual(addresses.ipv6, "2001:db8::4")
        XCTAssertNil(addresses.failure)
    }

    func testTaskCancellationDoesNotReportUnreachable() async {
        await withStubService(timeout: 5, configure: { $0.hangRequests = true }) { service in
            // 1. In-flight task cancelled before responses arrive must not report `.unreachable`.
            let inFlight = Task { await service.fetch() }
            try? await Task.sleep(for: .milliseconds(30))
            inFlight.cancel()
            let cancelledResult = await inFlight.value
            XCTAssertTrue(cancelledResult.isEmpty)
            XCTAssertNil(cancelledResult.failure, "cancelled fetch must not masquerade as .unreachable")

            // 2. Already-cancelled task returns immediately without issuing requests or reporting `.unreachable`.
            StubPublicIPProtocol.reset()
            let preCancelled = Task {
                while !Task.isCancelled { await Task.yield() }
                return await service.fetch()
            }
            preCancelled.cancel()
            let preResult = await preCancelled.value
            XCTAssertTrue(preResult.isEmpty)
            XCTAssertNil(preResult.failure)
            XCTAssertTrue(StubPublicIPProtocol.requests.isEmpty)
        }
    }

    func testAnErrorPageOrEmptyBodyIsNotAnAddress() {
        for invalid in [
            "<html>blocked</html>", "", "not an address",
            "999.999.999.999", "...", ":::", "dead.beef",
        ] {
            XCTAssertNil(PublicIPService.parseAddress(invalid), "expected nil for '\(invalid)'")
        }
    }

    func testEmbeddedNulBytesAreRejected() async {
        for (input, family) in [
            ("1.2.3.4\0garbage", PublicIPService.AddressFamily?.none), ("1.2.3.4\0garbage", .ipv4),
            ("::1\0garbage", nil), ("::1\0garbage", .ipv6), ("ip=1.2.3.4\0garbage\n", .ipv4),
        ] {
            XCTAssertNil(PublicIPService.parseAddress(input, expectedFamily: family))
        }

        let (addresses, _) = await fetchStub { $0.ipv4Body = "1.2.3.4\0garbage"; $0.ipv6Body = "::1\0garbage" }
        XCTAssertNil(addresses.ipv4)
        XCTAssertNil(addresses.ipv6)
        XCTAssertEqual(addresses.failure, .unreachable)
    }

    func testCrossFamilyResponsesAreRejected() async {
        for (text, family, expected) in [
            ("203.0.113.4", PublicIPService.AddressFamily.ipv4, "203.0.113.4"), ("2001:db8::4", .ipv4, nil),
            ("2001:db8::4", .ipv6, "2001:db8::4"), ("203.0.113.4", .ipv6, nil),
        ] {
            XCTAssertEqual(PublicIPService.parseAddress(text, expectedFamily: family), expected)
        }

        let (addresses, _) = await fetchStub { $0.ipv4Body = "2001:db8::4\n"; $0.ipv6Body = "203.0.113.4\n" }
        XCTAssertNil(addresses.ipv4, "ipv4Endpoint must reject an IPv6 address")
        XCTAssertNil(addresses.ipv6, "ipv6Endpoint must reject an IPv4 address")
        XCTAssertEqual(addresses.failure, .unreachable)
    }

    func testResponseBodiesExceeding4KiBAreRejected() async {
        @Sendable func padded(_ prefix: String, char: Character = " ", extra: Int = 0) -> String {
            prefix + String(repeating: char, count: PublicIPService.maxResponseBytes - prefix.utf8.count + extra)
        }
        let exactBody = padded("203.0.113.4\n")
        XCTAssertEqual(exactBody.utf8.count, PublicIPService.maxResponseBytes)
        XCTAssertEqual(PublicIPService.parseAddress(exactBody, expectedFamily: .ipv4), "203.0.113.4")
        XCTAssertNil(PublicIPService.parseAddress(exactBody + " ", expectedFamily: .ipv4))

        let (addresses, _) = await fetchStub {
            $0.ipv4Body = padded("203.0.113.4\n", char: "x", extra: 12)
            $0.ipv6Body = padded("2001:db8::4\n")
        }
        XCTAssertNil(addresses.ipv4, "responses larger than 4 KiB must be rejected")
        XCTAssertEqual(addresses.ipv6, "2001:db8::4")
    }

    func testHTTP5xxAnd429StatusCodesAreRejected() async {
        // Single-family 503 preserves the healthy family without reporting unreachable.
        let (partial, _) = await fetchStub {
            $0.ipv4Status = 503
            $0.ipv6Status = 200
        }
        XCTAssertNil(partial.ipv4)
        XCTAssertEqual(partial.ipv6, "2001:db8::4")
        XCTAssertNil(partial.failure)

        // Both families returning 5xx or 429 (even with valid IP bodies) report `.unreachable`.
        for (v4Status, v6Status) in [(500, 429), (429, 502), (503, 503)] {
            let (addresses, recorded) = await fetchStub {
                $0.ipv4Status = v4Status
                $0.ipv6Status = v6Status
            }
            assertDeclaredEndpoints(recorded)
            XCTAssertNil(addresses.ipv4, "HTTP \(v4Status) must be rejected")
            XCTAssertNil(addresses.ipv6, "HTTP \(v6Status) must be rejected")
            XCTAssertEqual(addresses.failure, .unreachable)
        }
    }

    func testRequestTimeoutExpirationReportsUnreachableOrPreservesOtherFamily() async {
        let started = ContinuousClock.now
        let (timedOut, recorded) = await fetchStub(timeout: 0.15) { $0.hangRequests = true }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2), "expired fetch must not hang")
        assertDeclaredEndpoints(recorded)
        XCTAssertTrue(timedOut.isEmpty)
        XCTAssertEqual(timedOut.failure, .unreachable)

        let (partial, _) = await fetchStub(timeout: 0.15) { $0.hangIPv4 = true }
        XCTAssertNil(partial.ipv4)
        XCTAssertEqual(partial.ipv6, "2001:db8::4")
        XCTAssertNil(partial.failure)
    }

    func testDefaultSessionUsesHardenedEphemeralConfiguration() async {
        let service = PublicIPService()
        let session = await service.session
        XCTAssertTrue(session !== URLSession.shared, "PublicIPService must not use URLSession.shared")
        let config = session.configuration
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertEqual(config.httpCookieAcceptPolicy, .never)
        XCTAssertNil(config.urlCache)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertEqual(config.timeoutIntervalForRequest, 5)
        XCTAssertEqual(config.timeoutIntervalForResource, 10)
        XCTAssertEqual(config.httpAdditionalHeaders?["User-Agent"] as? String, "Stat3")
    }
}

/// A URLProtocol stub: no socket, no DNS, no real request. It records exactly what `URLSession`
/// asks for and returns one fixed address per declared endpoint.
private final class StubPublicIPProtocol: URLProtocol {
    struct State: Sendable {
        var urls: [URL] = []
        var redirectIPv4 = false, hangRequests = false, hangIPv4 = false
        var ipv4Status = 200, ipv6Status = 200
        var ipv4Body = "203.0.113.4", ipv6Body = "2001:db8::4"
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())
    static func reset() { state.withLock { $0 = State() } }
    static func configure(_ update: @Sendable (inout State) -> Void) { state.withLock(update) }
    static var requests: [URL] { state.withLock(\.urls) }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
        let snapshot = Self.state.withLock { $0.urls.append(url); return $0 }
        if snapshot.hangRequests || (snapshot.hangIPv4 && url.host == "ipv4.icanhazip.com") { return }

        if url.host == "ipv4.icanhazip.com", snapshot.redirectIPv4 {
            let target = URL(string: "https://example.invalid/ip")!
            var redirected = request; redirected.url = target
            let response = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            return
        }

        let isIPv4 = url.host == "ipv4.icanhazip.com", isIPv6 = url.host == "ipv6.icanhazip.com"
        let status = isIPv4 ? snapshot.ipv4Status : (isIPv6 ? snapshot.ipv6Status : 200)
        let body = isIPv4 ? snapshot.ipv4Body : (isIPv6 ? snapshot.ipv6Body : "198.51.100.9")
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/plain"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
