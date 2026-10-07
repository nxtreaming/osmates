import Compression
import Foundation

/// A forward-only source of bytes: a file, or a decompressed stream.
final class ByteSource {
    private let readChunk: (Int) throws -> Data?
    private var buffer = Data()

    init(readChunk: @escaping (Int) throws -> Data?) {
        self.readChunk = readChunk
    }

    /// The decompressed bytes of an xz stream in `handle`. Compression's LZMA algorithm reads the xz format.
    static func xz(_ handle: FileHandle) throws -> ByteSource {
        let filter = try InputFilter<Data>(.decompress, using: .lzma, bufferCapacity: 1 << 20) { count in
            let data = try handle.read(upToCount: count)
            return data?.isEmpty == false ? data : nil
        }
        return ByteSource { count in try filter.readData(ofLength: count) }
    }

    /// Exactly `count` bytes, or nil at the end of the stream. A stream that ends part-way is an error.
    func read(exactly count: Int) throws -> Data? {
        while buffer.count < count {
            guard let chunk = try readChunk(max(count - buffer.count, 1 << 20)), !chunk.isEmpty else {
                if buffer.isEmpty { return nil }
                throw ImageError.truncatedArchive
            }
            buffer.append(chunk)
        }
        let result = buffer.prefix(count)
        buffer.removeFirst(count)
        return Data(result)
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
