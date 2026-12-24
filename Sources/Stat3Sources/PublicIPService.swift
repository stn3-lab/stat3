import Darwin
import Foundation
import Stat3Model

/// The one outbound request this app can make, and only after the user turns it on in
/// Settings → Modules → Network. The red-line guard allows `URLSession` in this file alone.
///
/// `ipv4.icanhazip.com` has only an A record and `ipv6.icanhazip.com` only an AAAA record, so DNS
/// picks the family instead of Happy Eyeballs guessing; the endpoint returns plain text and needs
/// no key. A family that cannot be reached stays `nil` rather than becoming an invented address.
public actor PublicIPService {
    public enum AddressFamily: Sendable { case ipv4, ipv6 }

    public static let ipv4Endpoint = URL(string: "https://ipv4.icanhazip.com") ?? URL(fileURLWithPath: "/")
    public static let ipv6Endpoint = URL(string: "https://ipv6.icanhazip.com") ?? URL(fileURLWithPath: "/")
    static let maxResponseBytes = 4_096

    private static let noRedirectDelegate = NoRedirectDelegate()
    private static let defaultSession = URLSession(configuration: makeEphemeralConfiguration())

    static func makeEphemeralConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 10
        configuration.httpAdditionalHeaders = ["User-Agent": "Stat3"]
        return configuration
    }

    let session: URLSession
    private let timeout: TimeInterval

    public init(session: URLSession? = nil, timeout: TimeInterval = 5) {
        (self.session, self.timeout) = (session ?? Self.defaultSession, timeout)
    }

    public func fetch() async -> PublicIPAddresses {
        guard !Task.isCancelled else { return PublicIPAddresses() }
        async let ipv4 = address(from: Self.ipv4Endpoint, family: .ipv4)
        async let ipv6 = address(from: Self.ipv6Endpoint, family: .ipv6)
        let result = PublicIPAddresses(ipv4: await ipv4, ipv6: await ipv6)
        guard !Task.isCancelled else { return result }
        return result.isEmpty ? PublicIPAddresses(failure: .unreachable) : result
    }

    private func address(from url: URL, family: AddressFamily) async -> String? {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: Self.noRedirectDelegate)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.expectedContentLength <= Int64(Self.maxResponseBytes) else { return nil }
            var body = Data()
            for try await byte in bytes {
                guard body.count < Self.maxResponseBytes else { return nil }
                body.append(byte)
            }
            return Self.parseAddress(String(decoding: body, as: UTF8.self), expectedFamily: family)
        } catch {
            return nil
        }
    }

    /// Accepts a plain-text body (the first non-empty line is the address) and the
    /// `cdn-cgi/trace` shape (`ip=` line). Pure so a fixed body can pin the parser in tests.
    public static func parseAddress(_ text: String, expectedFamily: AddressFamily? = nil) -> String? {
        guard text.utf8.count <= Self.maxResponseBytes else { return nil }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let candidate = lines.first(where: { $0.hasPrefix("ip=") })
            .map({ String($0.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines) })
            ?? lines.first(where: { !$0.isEmpty }) else { return nil }
        return isValidAddress(candidate, expectedFamily: expectedFamily) ? candidate : nil
    }

    /// Strict IPv4 / IPv6 validation via `inet_pton`. Rejects cross-family responses, embedded NUL
    /// bytes, HTML error pages, redirect bodies, and malformed strings that merely contain hex
    /// digits and separators.
    private static func isValidAddress(_ text: String, expectedFamily: AddressFamily?) -> Bool {
        guard !text.utf8.contains(0) else { return false }
        func matches(_ family: Int32) -> Bool {
            var addr = in6_addr()
            return text.withCString { inet_pton(family, $0, &addr) } == 1
        }
        return switch expectedFamily {
        case .ipv4: matches(AF_INET)
        case .ipv6: matches(AF_INET6)
        case nil: matches(AF_INET) || matches(AF_INET6)
        }
    }
}

/// A redirect from a declared endpoint must never be followed: the next request would leave the
/// two-host allowlist. `nil` tells `URLSession` to return the 3xx response instead.
private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}
