import Compression
import Foundation
import OSMatesDomain

// A diagnostics archive read back by its central directory, as unzip reads it, each entry checked by its CRC-32.
public struct ZipReader {
    public struct Entry: Sendable {
        public var name: String
        public var flags: UInt16
        public var method: UInt16
        public var crc: UInt32
        // Deflated or stored, and whole.
        public var stored: Int
        public var size: Int
        public var text: String
    }

    public var entries: [Entry] = []

    public init(_ data: Data) throws {
        let bytes = [UInt8](data)
        func u16(_ at: Int) -> Int { Int(bytes[at]) | Int(bytes[at + 1]) << 8 }
        func u32(_ at: Int) -> Int { u16(at) | u16(at + 2) << 16 }
        let end = bytes.count - 22
        guard end >= 0, u32(end) == 0x0605_4B50 else { throw ZipReaderError("no end record") }
        let count = u16(end + 10)
        var at = u32(end + 16)
        for _ in 0..<count {
            guard u32(at) == 0x0201_4B50 else { throw ZipReaderError("no central header at \(at)") }
            let (flags, method, crc) = (UInt16(u16(at + 8)), UInt16(u16(at + 10)), UInt32(u32(at + 16)))
            let (stored, size, nameLength, offset) = (u32(at + 20), u32(at + 24), u16(at + 28), u32(at + 42))
            let name = String(decoding: bytes[(at + 46)..<(at + 46 + nameLength)], as: UTF8.self)
            guard u32(offset) == 0x0403_4B50 else { throw ZipReaderError("no local header at \(offset)") }
            let start = offset + 30 + u16(offset + 26) + u16(offset + 28)
            let body = Array(bytes[start..<(start + stored)])
            let content = method == 8 ? Self.inflate(body, size: size) : body
            guard content.count == size, CRC32.checksum(content) == crc else {
                throw ZipReaderError("\(name) fails its CRC-32")
            }
            entries.append(
                Entry(
                    name: name, flags: flags, method: method, crc: crc, stored: stored, size: size,
                    text: String(decoding: content, as: UTF8.self)))
            at += 46 + nameLength + u16(at + 30) + u16(at + 32)
        }
    }

    static func inflate(_ bytes: [UInt8], size: Int) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: max(size, 1))
        let written = output.withUnsafeMutableBufferPointer { destination in
            bytes.withUnsafeBufferPointer { source in
                guard let target = destination.baseAddress, let origin = source.baseAddress else { return 0 }
                return compression_decode_buffer(target, destination.count, origin, source.count, nil, COMPRESSION_ZLIB)
            }
        }
        return Array(output.prefix(written))
    }

    // An entry by its path under the archive's folder.
    public func text(_ suffix: String) -> String? {
        entries.first { $0.name.hasSuffix("/" + suffix) }?.text
    }
}

public struct ZipReaderError: Error, CustomStringConvertible {
    public var description: String

    init(_ description: String) {
        self.description = description
    }
}
