import Foundation

/// Buffered per-connection HTTP/1.x input state. Releases oversized backing storage after large
/// requests so idle keep-alive connections do not retain peak multi-megabyte buffers indefinitely.
struct ConnectionBuffer: Sendable {
    static let maxRetainedCapacity = 65_536
    var data = Data(), headerSearchOffset = 0, headerRange: Range<Data.Index>?, sentContinue = false

    mutating func consume(_ count: Int) {
        if count >= data.count {
            if data.count > Self.maxRetainedCapacity { data = Data() } else { data.removeAll(keepingCapacity: true) }
        } else if count > 0 {
            data = Data(data[data.index(data.startIndex, offsetBy: count)...])
        }
        (headerSearchOffset, headerRange, sentContinue) = (0, nil, false)
    }
}

struct OTLPHTTPRequest: Sendable {
    let rawBody: Data
    let isGzip, isProtobuf, wantsKeepAlive: Bool
    let consumedBytes: Int
}

enum OTLPHTTPParseResult: Sendable { case incomplete, sendContinue, request(OTLPHTTPRequest), errorResponse(Data) }

/// Pure RFC 9112 HTTP/1.x request framing, header/chunk parsing, and response formatting for OTLP/HTTP.
enum OTLPHTTPParser {
    static let maxHeaderBytes = 16_384, maxChunkLineBytes = 4_096
    static let continueResponse = Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)
    private static let crlf = Data("\r\n".utf8), headerDelimiter = Data("\r\n\r\n".utf8)
    private enum ChunkedDecodeResult { case incomplete, invalid, payloadTooLarge, complete(body: Data, nextOffset: Data.Index) }

    static func parse(_ buffer: inout ConnectionBuffer, maxBodyBytes: Int) -> OTLPHTTPParseResult {
        guard let headerRange = findHeaderRange(in: &buffer) else {
            return buffer.data.count > maxHeaderBytes ? fail("431 Request Header Fields Too Large") : .incomplete
        }
        let data = buffer.data
        guard headerRange.lowerBound - data.startIndex <= maxHeaderBytes else { return fail("431 Request Header Fields Too Large") }
        guard let headerText = String(data: data[..<headerRange.lowerBound], encoding: .utf8) else { return fail("400 Bad Request") }
        let lines = headerText.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty else { return fail("400 Bad Request") }
        let httpVersion = String(parts[2])
        guard httpVersion == "HTTP/1.0" || httpVersion == "HTTP/1.1" else { return fail("400 Bad Request") }
        guard parts[0] == "POST" else { return fail("405 Method Not Allowed", extraHeaders: [("Allow", "POST")]) }
        let requestPath = parts[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        guard requestPath == "/v1/metrics" else { return fail("404 Not Found") }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), isValidHeaderName(line[..<colon]) else { return fail("400 Bad Request") }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "content-length", headers[name] != nil { return fail("400 Bad Request") }
            headers[name] = headers[name].map { "\($0), \(value)" } ?? value
        }
        // RFC 9112 §6.1 & §6.3: forbid Transfer-Encoding with Content-Length or on HTTP/1.0.
        guard headers["transfer-encoding"] == nil || (headers["content-length"] == nil && httpVersion != "HTTP/1.0") else {
            return fail("400 Bad Request")
        }

        let encoding = headerValue(headers, "content-encoding")
        let mediaType = headerValue(headers, "content-type")
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first?.trimmingCharacters(in: .whitespaces) ?? ""
        guard ["", "identity", "gzip"].contains(encoding),
              mediaType == "application/json" || mediaType == "application/x-protobuf" else {
            return fail("415 Unsupported Media Type")
        }
        let isGzip = encoding == "gzip", isProtobuf = mediaType == "application/x-protobuf"

        let expectsContinue: Bool
        if headers["expect"] != nil {
            let expectTokens = headerTokens(headers, "expect").filter { !$0.isEmpty }
            guard !expectTokens.isEmpty, expectTokens.allSatisfy({ $0 == "100-continue" }) else { return fail("417 Expectation Failed") }
            expectsContinue = httpVersion != "HTTP/1.0"
        } else { expectsContinue = false }
        let bodyStart = headerRange.upperBound

        let rawBody: Data, consumedBytes: Int
        if headers["transfer-encoding"] != nil {
            guard headerValue(headers, "transfer-encoding") == "chunked" else { return fail("400 Bad Request") }
            switch decodeChunkedBody(in: data, from: bodyStart, maxBodyBytes: maxBodyBytes) {
            case .incomplete: return incompleteOrContinue(&buffer, expectsContinue: expectsContinue)
            case .invalid: return fail("400 Bad Request")
            case .payloadTooLarge: return fail("413 Payload Too Large")
            case .complete(let decoded, let nextOffset): (rawBody, consumedBytes) = (decoded, nextOffset - data.startIndex)
            }
        } else if let lengthText = headers["content-length"] {
            guard !lengthText.isEmpty, lengthText.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let length = Int(lengthText) else { return fail("400 Bad Request") }
            guard length <= maxBodyBytes else { return fail("413 Payload Too Large") }
            guard data.endIndex - bodyStart >= length else { return incompleteOrContinue(&buffer, expectsContinue: expectsContinue) }
            rawBody = data.subdata(in: bodyStart..<(bodyStart + length))
            consumedBytes = (bodyStart + length) - data.startIndex
        } else { return fail("411 Length Required") }

        let connectionTokens = Set(headerTokens(headers, "connection"))
        let wantsKeepAlive = httpVersion == "HTTP/1.0" ? connectionTokens.contains("keep-alive") : !connectionTokens.contains("close")
        return .request(OTLPHTTPRequest(rawBody: rawBody, isGzip: isGzip, isProtobuf: isProtobuf, wantsKeepAlive: wantsKeepAlive, consumedBytes: consumedBytes))
    }

    static func response(
        _ status: String, bodyData: Data = Data(), contentType: String = "text/plain; charset=utf-8",
        extraHeaders: [(String, String)] = [], keepAlive: Bool = false
    ) -> Data {
        var headerText = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(bodyData.count)\r\n"
        for (name, value) in extraHeaders { headerText += "\(name): \(value)\r\n" }
        headerText += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        return Data(headerText.utf8) + bodyData
    }

    private static func findHeaderRange(in buffer: inout ConnectionBuffer) -> Range<Data.Index>? {
        if let cached = buffer.headerRange { return cached }
        let data = buffer.data, searchStart = data.startIndex + max(0, buffer.headerSearchOffset - 3)
        if searchStart < data.endIndex, let range = data.range(of: headerDelimiter, in: searchStart..<data.endIndex) {
            buffer.headerRange = range
            return range
        }
        buffer.headerSearchOffset = data.count
        return nil
    }
    private static func isValidHeaderName(_ name: Substring) -> Bool {
        !name.isEmpty && name.unicodeScalars.allSatisfy {
            switch $0.value {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x21, 0x23...0x27, 0x2A, 0x2B, 0x2D, 0x2E, 0x5E...0x60, 0x7C, 0x7E: true
            default: false
            }
        }
    }
    private static func headerValue(_ headers: [String: String], _ name: String) -> String {
        (headers[name] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
    }
    private static func headerTokens(_ headers: [String: String], _ name: String) -> [String] {
        headerValue(headers, name).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }
    private static func incompleteOrContinue(_ buffer: inout ConnectionBuffer, expectsContinue: Bool) -> OTLPHTTPParseResult {
        guard expectsContinue, !buffer.sentContinue else { return .incomplete }
        buffer.sentContinue = true
        return .sendContinue
    }
    private static func fail(_ status: String, text: String = "", extraHeaders: [(String, String)] = []) -> OTLPHTTPParseResult {
        .errorResponse(response(status, bodyData: Data(text.utf8), extraHeaders: extraHeaders))
    }

    private static func decodeChunkedBody(in data: Data, from bodyStart: Data.Index, maxBodyBytes: Int) -> ChunkedDecodeResult {
        var cursor = bodyStart, decoded = Data()
        while true {
            guard let lineEnd = data.range(of: crlf, in: cursor..<data.endIndex) else {
                return (data.endIndex - cursor) > maxChunkLineBytes ? .invalid : .incomplete
            }
            let lineSlice = data[cursor..<lineEnd.lowerBound]
            guard lineSlice.count <= maxChunkLineBytes, let lineText = String(data: lineSlice, encoding: .ascii) else { return .invalid }
            var sizeSub = lineText.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0]
            while sizeSub.last == " " || sizeSub.last == "\t" { sizeSub = sizeSub.dropLast() }
            guard !sizeSub.isEmpty, sizeSub.allSatisfy(\.isHexDigit), let chunkSize = Int(sizeSub, radix: 16), chunkSize >= 0 else {
                return .invalid
            }

            cursor = lineEnd.upperBound
            if chunkSize == 0 {
                var trailerBytes = 0
                while true {
                    guard let trailerEnd = data.range(of: crlf, in: cursor..<data.endIndex) else {
                        return (trailerBytes + (data.endIndex - cursor)) > maxHeaderBytes ? .invalid : .incomplete
                    }
                    if trailerEnd.lowerBound == cursor { return .complete(body: decoded, nextOffset: trailerEnd.upperBound) }
                    trailerBytes += trailerEnd.upperBound - cursor
                    if trailerBytes > maxHeaderBytes { return .invalid }
                    cursor = trailerEnd.upperBound
                }
            }

            if chunkSize > maxBodyBytes - decoded.count { return .payloadTooLarge }
            guard data.endIndex - cursor >= 2 && data.endIndex - cursor - 2 >= chunkSize else { return .incomplete }
            let chunkEnd = cursor + chunkSize
            guard data[chunkEnd] == 0x0D, data[chunkEnd + 1] == 0x0A else { return .invalid }
            decoded.append(data[cursor..<chunkEnd])
            cursor = chunkEnd + 2
        }
    }
}
