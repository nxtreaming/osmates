import Compression
import Foundation
import OSMatesDomain

// A forward-only source of bytes: a file, or a decompressed stream, which stops past `limit` bytes.
final class ByteSource {
    private let readChunk: (Int) throws -> Data?
    private var buffer = Data()
    private let limit: UInt64
    private(set) var delivered: UInt64 = 0

    init(limit: UInt64 = .max, readChunk: @escaping (Int) throws -> Data?) {
        self.readChunk = readChunk
        self.limit = limit
    }

    // Compression's LZMA algorithm reads the xz format.
    static func xz(_ handle: FileHandle, limit: UInt64 = .max) throws -> ByteSource {
        try xz(
            limit: limit,
            readingUpTo: { count in
                let data = try handle.read(upToCount: count)
                return data?.isEmpty == false ? data : nil
            })
    }

    static func xz(limit: UInt64 = .max, readingUpTo read: @escaping (Int) throws -> Data?) throws -> ByteSource {
        let filter = try InputFilter<Data>(.decompress, using: .lzma, bufferCapacity: 1 << 20, readingFrom: read)
        return ByteSource(limit: limit) { count in try filter.readData(ofLength: count) }
    }

    private func next(_ count: Int) throws -> Data? {
        guard let chunk = try readChunk(count), !chunk.isEmpty else { return nil }
        let (total, overflow) = delivered.addingReportingOverflow(UInt64(chunk.count))
        guard !overflow, total <= limit else { throw ImageError.unsupportedImage(.tooLarge(total)) }
        delivered = total
        return chunk
    }

    // Up to `count` bytes, or nil at the end of the stream.
    func read(upTo count: Int) throws -> Data? {
        if buffer.isEmpty {
            return try next(count)
        }
        let result = buffer.prefix(count)
        buffer.removeFirst(result.count)
        return Data(result)
    }

    // Exactly `count` bytes, or nil at the end of the stream. A stream that ends part-way is an error.
    func read(exactly count: Int) throws -> Data? {
        while buffer.count < count {
            guard let chunk = try next(max(count - buffer.count, 1 << 20)) else {
                if buffer.isEmpty { return nil }
                throw ImageError.truncatedArchive
            }
            buffer.append(chunk)
        }
        let result = buffer.prefix(count)
        buffer.removeFirst(count)
        return Data(result)
    }

    // Up to `count` bytes from the front, fewer at the end of the stream, left to be read.
    func peek(upTo count: Int) throws -> Data {
        while buffer.count < count, let chunk = try next(count - buffer.count) {
            buffer.append(chunk)
        }
        return Data(buffer.prefix(count))
    }

    func skip(_ count: UInt64) throws {
        var left = count
        while left > 0 {
            let step = Int(min(left, 1 << 20))
            guard try read(exactly: step) != nil else { throw ImageError.truncatedArchive }
            left -= UInt64(step)
        }
    }
}
