import Foundation
import zlib

enum GzipError: Error, Equatable { case invalid, payloadTooLarge }

/// Streaming RFC 1952 gzip decoder backed by macOS system `zlib`.
/// Supports concatenated multi-member payloads (capped at `maxMembers`), full header flags,
/// CRC32/ISIZE validation, and bounded output expansion.
enum OTLPGzipDecoder {
    static let maxMembers = 64

    private static let outputChunkBytes = 16_384

    static func decompress(_ data: Data, maxOutputBytes: Int) throws -> Data {
        guard data.count >= 18 else { throw GzipError.invalid }
        guard data.count <= Int(UInt32.max) else { throw GzipError.payloadTooLarge }

        return try data.withUnsafeBytes { raw in
            guard let srcBase = raw.bindMemory(to: UInt8.self).baseAddress else { throw GzipError.invalid }
            var stream = z_stream()
            stream.next_in = UnsafeMutablePointer(mutating: srcBase)
            stream.avail_in = uInt(raw.count)

            guard inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
                throw GzipError.invalid
            }
            defer { inflateEnd(&stream) }

            let limit = max(maxOutputBytes, 0)
            let chunkSize = limit < Self.outputChunkBytes ? limit + 1 : Self.outputChunkBytes
            var chunk = [UInt8](repeating: 0, count: chunkSize)
            var output = Data()
            var memberCount = 1

            return try chunk.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { throw GzipError.invalid }
                while true {
                    let remaining = limit - output.count
                    let targetSize = remaining < chunkSize ? remaining + 1 : chunkSize
                    let prevAvailIn = stream.avail_in
                    stream.next_out = dstBase
                    stream.avail_out = uInt(targetSize)

                    let status = inflate(&stream, Z_NO_FLUSH)
                    let produced = targetSize - Int(stream.avail_out)
                    if produced > 0 {
                        if output.count + produced > limit { throw GzipError.payloadTooLarge }
                        output.append(dstBase, count: produced)
                    }

                    switch status {
                    case Z_STREAM_END:
                        if stream.avail_in == 0 { return output }
                        memberCount += 1
                        if memberCount > Self.maxMembers { throw GzipError.payloadTooLarge }
                        guard inflateReset(&stream) == Z_OK else { throw GzipError.invalid }
                    case Z_OK:
                        if produced == 0 && stream.avail_in == prevAvailIn { throw GzipError.invalid }
                    default:
                        throw GzipError.invalid
                    }
                }
            }
        }
    }
}
