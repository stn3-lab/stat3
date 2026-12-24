import Foundation

/// Buffered per-connection HTTP/1.x input state. Maintains an incremental read cursor and cached
/// parsed header / chunked body state so `.incomplete` TCP reads never re-parse headers or
/// previously decoded chunks, while releasing oversized backing storage after large requests.
struct ConnectionBuffer: Sendable {
    static let maxRetainedCapacity = 65_536

    struct ParsedHeader: Sendable {
        enum Framing: Sendable { case contentLength(Int), chunked }
        let bodyStartOffset: Int
        let isGzip, isProtobuf, wantsKeepAlive, expectsContinue: Bool
        let framing: Framing
    }

    struct ChunkedBodyState: Sendable {
        enum Phase: Sendable {
            case sizeLine(searchOffset: Int)
            case chunkData(size: Int)
            case trailers(trailerBytes: Int, searchOffset: Int)
        }
        var cursorOffset: Int
        var phase: Phase
        var decoded = Data()
    }

    var data = Data()
    private(set) var readOffset = 0
    var headerSearchOffset = 0, headerRange: Range<Data.Index>?, sentContinue = false
    fileprivate var parsedHeader: ParsedHeader?
    fileprivate var chunkedState: ChunkedBodyState?
    private(set) var headerParseCount = 0

    init(data: Data = Data()) { self.data = data }

    var unreadCount: Int { max(0, data.count - readOffset) }
    var isEmpty: Bool { readOffset >= data.count }

    fileprivate mutating func recordHeaderParsed() { headerParseCount += 1 }

    mutating func consume(_ count: Int) {
        let newOffset = readOffset + max(0, count)
        if newOffset >= data.count {
            if data.count > Self.maxRetainedCapacity { data = Data() } else { data.removeAll(keepingCapacity: true) }
            readOffset = 0
        } else if data.count > Self.maxRetainedCapacity && newOffset >= Self.maxRetainedCapacity {
            data = Data(data[(data.startIndex + newOffset)...])
            readOffset = 0
        } else {
            readOffset = newOffset
        }
        (headerSearchOffset, headerRange, sentContinue) = (0, nil, false)
        (parsedHeader, chunkedState) = (nil, nil)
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
    private enum HeaderParseResult { case incomplete, parsed(ConnectionBuffer.ParsedHeader), errorResponse(Data) }
    private enum ChunkedDecodeResult { case incomplete, invalid, payloadTooLarge, complete(body: Data, consumedBytes: Int) }

    static func parse(_ buffer: inout ConnectionBuffer, maxBodyBytes: Int) -> OTLPHTTPParseResult {
        let header: ConnectionBuffer.ParsedHeader
        if let cached = buffer.parsedHeader {
            header = cached
        } else {
            switch parseHeader(in: &buffer, maxBodyBytes: maxBodyBytes) {
            case .incomplete: return .incomplete
            case .errorResponse(let response): return .errorResponse(response)
            case .parsed(let parsed):
                buffer.parsedHeader = parsed
                header = parsed
            }
        }

        let data = buffer.data, base = data.startIndex + buffer.readOffset
        let rawBody: Data, consumedBytes: Int
        switch header.framing {
        case .chunked:
            switch decodeChunkedIncremental(in: &buffer, bodyStartOffset: header.bodyStartOffset, maxBodyBytes: maxBodyBytes) {
            case .incomplete: return incompleteOrContinue(&buffer, expectsContinue: header.expectsContinue)
            case .invalid: return fail("400 Bad Request")
            case .payloadTooLarge: return fail("413 Payload Too Large")
            case .complete(let decoded, let consumed): (rawBody, consumedBytes) = (decoded, consumed)
            }
        case .contentLength(let length):
            guard length <= maxBodyBytes else { return fail("413 Payload Too Large") }
            let bodyStart = base + header.bodyStartOffset
            guard data.endIndex - bodyStart >= length else { return incompleteOrContinue(&buffer, expectsContinue: header.expectsContinue) }
            rawBody = data.subdata(in: bodyStart..<(bodyStart + length))
            consumedBytes = header.bodyStartOffset + length
        }

        return .request(OTLPHTTPRequest(rawBody: rawBody, isGzip: header.isGzip, isProtobuf: header.isProtobuf,
                                        wantsKeepAlive: header.wantsKeepAlive, consumedBytes: consumedBytes))
    }

    static func response(
        _ status: String, bodyData: Data = Data(), contentType: String = "text/plain; charset=utf-8",
        extraHeaders: [(String, String)] = [], keepAlive: Bool = false
    ) -> Data {
        var headerText = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(bodyData.count)\r\n"
        for (name, value) in extraHeaders { headerText += "\(name): \(value)\r\n" }
        headerText += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        var out = Data()
        out.reserveCapacity(headerText.utf8.count + bodyData.count)
        out.append(contentsOf: headerText.utf8)
        out.append(bodyData)
        return out
    }

    private static func parseHeader(in buffer: inout ConnectionBuffer, maxBodyBytes: Int) -> HeaderParseResult {
        guard let headerRange = findHeaderRange(in: &buffer) else {
            return buffer.unreadCount > maxHeaderBytes ? .errorResponse(errorBytes("431 Request Header Fields Too Large")) : .incomplete
        }
        let data = buffer.data, base = data.startIndex + buffer.readOffset
        guard headerRange.lowerBound - base <= maxHeaderBytes else { return .errorResponse(errorBytes("431 Request Header Fields Too Large")) }
        buffer.recordHeaderParsed()
        guard let headerText = String(data: data[base..<headerRange.lowerBound], encoding: .utf8) else { return .errorResponse(errorBytes("400 Bad Request")) }
        let lines = headerText.split(separator: "\r\n", omittingEmptySubsequences: false)
        let parts = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[1].isEmpty else { return .errorResponse(errorBytes("400 Bad Request")) }
        let httpVersion = String(parts[2])
        guard httpVersion == "HTTP/1.0" || httpVersion == "HTTP/1.1" else { return .errorResponse(errorBytes("400 Bad Request")) }
        guard parts[0] == "POST" else { return .errorResponse(errorBytes("405 Method Not Allowed", extraHeaders: [("Allow", "POST")])) }
        let requestPath = parts[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        guard requestPath == "/v1/metrics" else { return .errorResponse(errorBytes("404 Not Found")) }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), isValidHeaderName(line[..<colon]) else { return .errorResponse(errorBytes("400 Bad Request")) }
            let name = line[..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if (name == "content-length" || name == "host"), headers[name] != nil { return .errorResponse(errorBytes("400 Bad Request")) }
            headers[name] = headers[name].map { "\($0), \(value)" } ?? value
        }
        // RFC 9112 §6.1 & §6.3: forbid Transfer-Encoding with Content-Length or on HTTP/1.0.
        guard headers["transfer-encoding"] == nil || (headers["content-length"] == nil && httpVersion != "HTTP/1.0") else {
            return .errorResponse(errorBytes("400 Bad Request"))
        }
        // DNS rebinding & browser CSRF guard: forbid browser fetch headers and non-loopback Host values.
        if headers["origin"] != nil || headers["sec-fetch-site"] != nil {
            return .errorResponse(errorBytes("403 Forbidden"))
        }
        if let host = headers["host"] {
            guard isAllowedLoopbackHost(host) else { return .errorResponse(errorBytes("403 Forbidden")) }
        } else if httpVersion == "HTTP/1.1" {
            return .errorResponse(errorBytes("400 Bad Request"))
        }

        let encoding = headerValue(headers, "content-encoding")
        let mediaType = headerValue(headers, "content-type")
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first?.trimmingCharacters(in: .whitespaces) ?? ""
        guard encoding.isEmpty || encoding == "identity" || encoding == "gzip",
              mediaType == "application/json" || mediaType == "application/x-protobuf" else {
            return .errorResponse(errorBytes("415 Unsupported Media Type"))
        }
        let isGzip = encoding == "gzip", isProtobuf = mediaType == "application/x-protobuf"

        let expectsContinue: Bool
        if headers["expect"] != nil {
            let expectTokens = headerTokens(headers, "expect").filter { !$0.isEmpty }
            guard !expectTokens.isEmpty, expectTokens.allSatisfy({ $0 == "100-continue" }) else { return .errorResponse(errorBytes("417 Expectation Failed")) }
            expectsContinue = httpVersion != "HTTP/1.0"
        } else { expectsContinue = false }

        let framing: ConnectionBuffer.ParsedHeader.Framing
        if headers["transfer-encoding"] != nil {
            guard headerValue(headers, "transfer-encoding") == "chunked" else { return .errorResponse(errorBytes("400 Bad Request")) }
            framing = .chunked
        } else if let lengthText = headers["content-length"] {
            guard !lengthText.isEmpty, lengthText.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let length = Int(lengthText) else {
                return .errorResponse(errorBytes("400 Bad Request"))
            }
            guard length <= maxBodyBytes else { return .errorResponse(errorBytes("413 Payload Too Large")) }
            framing = .contentLength(length)
        } else { return .errorResponse(errorBytes("411 Length Required")) }

        let connectionTokens = Set(headerTokens(headers, "connection"))
        let wantsKeepAlive = httpVersion == "HTTP/1.0" ? connectionTokens.contains("keep-alive") : !connectionTokens.contains("close")
        return .parsed(ConnectionBuffer.ParsedHeader(
            bodyStartOffset: headerRange.upperBound - base,
            isGzip: isGzip, isProtobuf: isProtobuf, wantsKeepAlive: wantsKeepAlive,
            expectsContinue: expectsContinue, framing: framing
        ))
    }

    private static func findHeaderRange(in buffer: inout ConnectionBuffer) -> Range<Data.Index>? {
        if let cached = buffer.headerRange { return cached }
        let data = buffer.data, base = data.startIndex + buffer.readOffset
        let searchStart = base + max(0, buffer.headerSearchOffset - 3)
        if searchStart < data.endIndex, let range = data.range(of: headerDelimiter, in: searchStart..<data.endIndex) {
            buffer.headerRange = range
            return range
        }
        buffer.headerSearchOffset = max(0, data.endIndex - base)
        return nil
    }
    static func isAllowedLoopbackHost(_ value: String) -> Bool {
        let lowered = value.trimmingCharacters(in: .whitespaces).lowercased()
        let host: Substring, port: Substring?
        if lowered.hasPrefix("[") {
            guard let close = lowered.firstIndex(of: "]") else { return false }
            host = lowered[...close]
            let rest = lowered[lowered.index(after: close)...]
            if rest.isEmpty { port = nil }
            else if rest.first == ":" { port = rest.dropFirst() }
            else { return false }
        } else if let colon = lowered.firstIndex(of: ":") {
            host = lowered[..<colon]
            port = lowered[lowered.index(after: colon)...]
        } else {
            host = lowered[...]
            port = nil
        }
        guard host == "127.0.0.1" || host == "localhost" || host == "[::1]" else { return false }
        guard let port else { return true }
        return !port.isEmpty && port.utf8.allSatisfy({ (0x30...0x39).contains($0) }) && UInt16(port) != nil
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
    private static func errorBytes(_ status: String, text: String = "", extraHeaders: [(String, String)] = []) -> Data {
        response(status, bodyData: Data(text.utf8), extraHeaders: extraHeaders)
    }
    private static func fail(_ status: String, text: String = "", extraHeaders: [(String, String)] = []) -> OTLPHTTPParseResult {
        .errorResponse(errorBytes(status, text: text, extraHeaders: extraHeaders))
    }

    private static func decodeChunkedIncremental(
        in buffer: inout ConnectionBuffer, bodyStartOffset: Int, maxBodyBytes: Int
    ) -> ChunkedDecodeResult {
        var state: ConnectionBuffer.ChunkedBodyState
        if let existing = buffer.chunkedState {
            buffer.chunkedState = nil
            state = existing
        } else {
            state = ConnectionBuffer.ChunkedBodyState(cursorOffset: bodyStartOffset, phase: .sizeLine(searchOffset: bodyStartOffset))
        }

        let data = buffer.data, base = data.startIndex + buffer.readOffset
        var cursor = base + state.cursorOffset
        while true {
            switch state.phase {
            case .sizeLine(let searchOffset):
                let scanStart = base + max(cursor - base, searchOffset - 1)
                guard scanStart < data.endIndex, let lineEnd = data.range(of: crlf, in: scanStart..<data.endIndex) else {
                    if (data.endIndex - cursor) > maxChunkLineBytes { return .invalid }
                    state.cursorOffset = cursor - base
                    state.phase = .sizeLine(searchOffset: data.endIndex - base)
                    buffer.chunkedState = state
                    return .incomplete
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
                    state.phase = .trailers(trailerBytes: 0, searchOffset: cursor - base)
                } else {
                    if chunkSize > maxBodyBytes - state.decoded.count { return .payloadTooLarge }
                    state.phase = .chunkData(size: chunkSize)
                }

            case .chunkData(let chunkSize):
                if chunkSize > maxBodyBytes - state.decoded.count { return .payloadTooLarge }
                let available = data.endIndex - cursor
                guard available >= 2 && available - 2 >= chunkSize else {
                    state.cursorOffset = cursor - base
                    buffer.chunkedState = state
                    return .incomplete
                }
                let chunkEnd = cursor + chunkSize
                guard data[chunkEnd] == 0x0D, data[chunkEnd + 1] == 0x0A else { return .invalid }
                state.decoded.append(data[cursor..<chunkEnd])
                cursor = chunkEnd + 2
                state.phase = .sizeLine(searchOffset: cursor - base)

            case .trailers(var trailerBytes, let searchOffset):
                let scanStart = base + max(cursor - base, searchOffset - 1)
                guard scanStart < data.endIndex, let trailerEnd = data.range(of: crlf, in: scanStart..<data.endIndex) else {
                    if (trailerBytes + (data.endIndex - cursor)) > maxHeaderBytes { return .invalid }
                    state.cursorOffset = cursor - base
                    state.phase = .trailers(trailerBytes: trailerBytes, searchOffset: data.endIndex - base)
                    buffer.chunkedState = state
                    return .incomplete
                }
                if trailerEnd.lowerBound == cursor {
                    return .complete(body: state.decoded, consumedBytes: trailerEnd.upperBound - base)
                }
                trailerBytes += trailerEnd.upperBound - cursor
                if trailerBytes > maxHeaderBytes { return .invalid }
                cursor = trailerEnd.upperBound
                state.phase = .trailers(trailerBytes: trailerBytes, searchOffset: cursor - base)
            }
        }
    }
}
