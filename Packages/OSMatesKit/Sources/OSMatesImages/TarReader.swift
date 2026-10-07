import Foundation

/// Reads entries from a tar stream: POSIX ustar and GNU archives, including GNU sparse files (type `S`), which is
/// how vendors such as Debian store a disk image whose free space is zeros.
struct TarReader {
    struct Entry {
        var name: String
        /// The file's size once extracted.
        var size: UInt64
        /// Where the stored data goes in the file, in order. A regular file has one region.
        var regions: [Region]
        var isRegularFile: Bool
    }

    struct Region: Equatable {
        var offset: UInt64
        var length: UInt64
    }

    private var input: ByteSource
    private var pendingSkip: UInt64 = 0

    init(_ input: ByteSource) {
        self.input = input
    }

    /// The next entry, or nil at the end of the archive. Call `read(_:into:)` to consume its data; otherwise it
    /// is skipped.
    mutating func next() throws -> Entry? {
        try input.skip(pendingSkip)
        pendingSkip = 0
        var longName: String?
        while true {
            guard let header = try input.read(exactly: 512) else { return nil }
            if header.allSatisfy({ $0 == 0 }) { return nil }
            try Self.verifyChecksum(header)
            let type = header[156]
            let stored = try Self.octal(header, 124, 12)
            switch type {
            case UInt8(ascii: "L"):  // GNU long name: the data is the next entry's name.
                guard let data = try input.read(exactly: Int(stored)) else { throw ImageError.truncatedArchive }
                try input.skip(Self.padding(stored))
                longName = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
                continue
            case UInt8(ascii: "x"), UInt8(ascii: "g"):  // PAX headers: nothing here needs them.
                try input.skip(stored + Self.padding(stored))
                continue
            default:
                break
            }
            let name = longName ?? Self.name(header)
            var entry = Entry(
                name: name, size: stored, regions: [Region(offset: 0, length: stored)], isRegularFile: true)
            switch type {
            case UInt8(ascii: "0"), 0:
                break
            case UInt8(ascii: "S"):
                entry.size = try Self.octal(header, 483, 12)
                entry.regions = try sparseMap(header)
            default:
                entry.isRegularFile = false
            }
            pendingSkip = stored + Self.padding(stored)
            return entry
        }
    }

    /// Writes the current entry's data to `output` at its regions' offsets.
    mutating func read(_ entry: Entry, into output: SparseFileWriter) throws {
        var remaining = pendingSkip
        for region in entry.regions {
            var offset = region.offset
            var left = region.length
            while left > 0 {
                let count = Int(min(left, 1 << 20))
                guard let chunk = try input.read(exactly: count) else { throw ImageError.truncatedArchive }
                try output.write(chunk, at: offset)
                offset += UInt64(count)
                left -= UInt64(count)
                remaining -= UInt64(count)
            }
        }
        try input.skip(remaining)
        pendingSkip = 0
        try output.finish(size: entry.size)
    }

    /// The regions of a GNU sparse file: up to four in the header, then 21 in each extension block.
    private mutating func sparseMap(_ header: Data) throws -> [Region] {
        var regions = try Self.regions(header, at: 386, count: 4)
        var extended = header[header.startIndex + 482] != 0
        while extended {
            guard let block = try input.read(exactly: 512) else { throw ImageError.truncatedArchive }
            regions += try Self.regions(block, at: 0, count: 21)
            extended = block[block.startIndex + 504] != 0
        }
        return regions
    }

    private static func regions(_ block: Data, at start: Int, count: Int) throws -> [Region] {
        var regions: [Region] = []
        for index in 0..<count {
            let base = start + index * 24
            guard block[block.startIndex + base] != 0 else { break }
            regions.append(Region(offset: try octal(block, base, 12), length: try octal(block, base + 12, 12)))
        }
        return regions
    }

    private static func name(_ header: Data) -> String {
        let name = String(decoding: header.prefix(100).prefix { $0 != 0 }, as: UTF8.self)
        // ustar keeps a prefix for long paths; GNU uses those bytes for other fields.
        let isUstar = header[header.startIndex + 257..<header.startIndex + 263] == Data("ustar\0".utf8)
        let prefix =
            isUstar ? String(decoding: header.dropFirst(345).prefix(155).prefix { $0 != 0 }, as: UTF8.self) : ""
        return prefix.isEmpty ? name : prefix + "/" + name
    }

    /// A numeric field: octal digits, or base-256 when the first byte has its high bit set (GNU, for large sizes).
    static func octal(_ data: Data, _ offset: Int, _ length: Int) throws -> UInt64 {
        let field = data[data.startIndex + offset..<data.startIndex + offset + length]
        if let first = field.first, first & 0x80 != 0 {
            return field.dropFirst().reduce(UInt64(first & 0x7F)) { $0 << 8 | UInt64($1) }
        }
        let digits = field.prefix { $0 != 0 && $0 != UInt8(ascii: " ") }.drop { $0 == UInt8(ascii: " ") }
        guard let value = UInt64(String(decoding: digits, as: UTF8.self), radix: 8) ?? (digits.isEmpty ? 0 : nil)
        else { throw ImageError.invalidArchive("bad number field at \(offset)") }
        return value
    }

    private static func verifyChecksum(_ header: Data) throws {
        let recorded = try octal(header, 148, 8)
        var sum: UInt64 = 0
        for (index, byte) in header.enumerated() {
            sum += (148..<156).contains(index) ? UInt64(UInt8(ascii: " ")) : UInt64(byte)
        }
        guard sum == recorded else { throw ImageError.invalidArchive("header checksum mismatch") }
    }

    private static func padding(_ size: UInt64) -> UInt64 {
        (512 - size % 512) % 512
    }
}
