import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesImages

@Suite(.timeLimit(.minutes(1))) struct TarReaderTests {
    // A GNU sparse entry (type `S`), built the way GNU tar writes one: the regions in the header, the stored data
    // back to back, then padding to a whole block.
    func gnuSparseArchive(name: String, realSize: UInt64, regions: [(offset: UInt64, data: Data)]) -> Data {
        var header = Data(repeating: 0, count: 512)
        func put(_ text: String, at offset: Int) {
            header.replaceSubrange(offset..<offset + text.utf8.count, with: Data(text.utf8))
        }
        func octal(_ value: UInt64, width: Int) -> String {
            String(value, radix: 8).leftPadded(to: width - 1) + "\0"
        }
        let stored = regions.reduce(0) { $0 + UInt64($1.data.count) }
        put(name, at: 0)
        put("0000644\0", at: 100)
        put("0000000\0", at: 108)
        put("0000000\0", at: 116)
        put(octal(stored, width: 12), at: 124)
        put(octal(0, width: 12), at: 136)
        put("S", at: 156)
        put("ustar  \0", at: 257)
        for (index, region) in regions.enumerated() {
            put(octal(region.offset, width: 12), at: 386 + index * 24)
            put(octal(UInt64(region.data.count), width: 12), at: 386 + index * 24 + 12)
        }
        put(octal(realSize, width: 12), at: 483)
        put("        ", at: 148)
        let sum = header.reduce(0) { $0 + UInt64($1) }
        put(octal(sum, width: 7) + " ", at: 148)

        var archive = header
        for region in regions { archive.append(region.data) }
        archive.append(Data(repeating: 0, count: Int((512 - stored % 512) % 512)))
        archive.append(Data(repeating: 0, count: 1024))
        return archive
    }

    @Test func extractsAGNUSparseFileWithHoles() throws {
        let first = Data(repeating: 0x11, count: 1000)
        let second = Data(repeating: 0x22, count: 70_000)
        let archive = gnuSparseArchive(
            name: "disk.raw", realSize: 10 << 20, regions: [(0, first), (5 << 20, second)])
        var chunks = [archive]
        var reader = TarReader(ByteSource { _ in chunks.isEmpty ? nil : chunks.removeFirst() })
        let entry = try #require(try reader.next())
        #expect(entry.name == "disk.raw")
        #expect(entry.size == 10 << 20)
        #expect(entry.regions == [.init(offset: 0, length: 1000), .init(offset: 5 << 20, length: 70_000)])

        let output = FileManager.default.temporaryDirectory.appending(path: "osmates-sparse-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: output) }
        try reader.read(entry, into: SparseFileWriter(creating: output))
        #expect(try reader.next() == nil)

        let extracted = try Data(contentsOf: output)
        var expected = Data(repeating: 0, count: 10 << 20)
        expected.replaceSubrange(0..<1000, with: first)
        expected.replaceSubrange((5 << 20)..<(5 << 20) + 70_000, with: second)
        #expect(extracted == expected)
    }

    @Test func rejectsAHeaderWithABadChecksum() throws {
        var archive = gnuSparseArchive(name: "disk.raw", realSize: 1024, regions: [(0, Data(repeating: 1, count: 10))])
        archive[0] = UInt8(ascii: "x")
        var chunks = [archive]
        var reader = TarReader(ByteSource { _ in chunks.isEmpty ? nil : chunks.removeFirst() })
        #expect(throws: ImageError.invalidArchive("header checksum mismatch")) { try reader.next() }
    }

    // A header of `type` whose size field is `size`, or the raw field when given, and its checksum.
    static func header(name: String = "file", type: Character = "0", size: UInt64 = 0, sizeField: Data? = nil) -> Data {
        var header = Data(repeating: 0, count: 512)
        func put(_ text: String, at offset: Int) {
            header.replaceSubrange(offset..<offset + text.utf8.count, with: Data(text.utf8))
        }
        put(name, at: 0)
        put("0000644\0", at: 100)
        if let sizeField {
            header.replaceSubrange(124..<136, with: sizeField)
        } else {
            put(String(size, radix: 8).leftPadded(to: 11) + "\0", at: 124)
        }
        put(String(type), at: 156)
        put("ustar  \0", at: 257)
        put("        ", at: 148)
        let sum = header.reduce(0) { $0 + UInt64($1) }
        put(String(sum, radix: 8).leftPadded(to: 6) + "\0 ", at: 148)
        return header
    }

    func refusal(_ archive: Data) -> String? {
        var chunks = [archive + Data(count: 1024)]
        var reader = TarReader(ByteSource { _ in chunks.isEmpty ? nil : chunks.removeFirst() })
        do {
            _ = try reader.next()
            return nil
        } catch ImageError.unsupportedImage(.archive(let reason)) {
            return reason
        } catch {
            return "\(error)"
        }
    }

    // ADR-0090: names, PAX headers, numbers and sparse maps are bounded before they are read, and never trap.
    @Test func refusesLongNamesAndLargePAXHeaders() {
        #expect(refusal(Self.header(type: "L", size: 4097)) == "a file name is longer than 4 KiB")
        #expect(refusal(Self.header(type: "x", size: (64 << 10) + 1)) == "a PAX header is larger than 64 KiB")
        let pax = Data("30 GNU.sparse.map=0,512,1024,8\n".utf8)
        let archive =
            Self.header(type: "x", size: UInt64(pax.count)) + pax + Data(count: 512 - pax.count)
            + Self.header(name: "disk.raw", size: 0)
        #expect(refusal(archive)?.contains("PAX format") == true)
    }

    @Test func refusesNumbersFrom2To63() {
        var field = Data(repeating: 0, count: 12)
        field[0] = 0x80
        field[4] = 0x80
        #expect(throws: ImageError.unsupportedImage(.archive("a number field reaches 2^63"))) {
            try TarReader.octal(field, 0, 12)
        }
        field = Data(repeating: 0xFF, count: 12)
        #expect(throws: ImageError.unsupportedImage(.archive("a number field is negative"))) {
            try TarReader.octal(field, 0, 12)
        }
    }

    @Test func refusesSparseMapsThatLie() {
        func sparse(_ regions: [(UInt64, Int)], realSize: UInt64 = 1 << 20) -> Data {
            gnuSparseArchive(
                name: "disk.raw", realSize: realSize,
                regions: regions.map { ($0.0, Data(repeating: 1, count: $0.1)) })
        }
        #expect(refusal(sparse([(4096, 512), (0, 512)])) == "a sparse map's regions overlap or are not sorted")
        #expect(refusal(sparse([(0, 1024), (512, 512)])) == "a sparse map's regions overlap or are not sorted")
        #expect(
            refusal(sparse([(0, 512), ((1 << 20) - 256, 512)])) == "a sparse map's region lies past its file's end")
        var lying = sparse([(0, 512), (4096, 512)])
        // The stored size says 512 bytes, the map 1024.
        lying.replaceSubrange(124..<136, with: Data("00000001000\0".utf8))
        lying.replaceSubrange(148..<156, with: Data("        ".utf8))
        let sum = lying.prefix(512).reduce(0) { $0 + UInt64($1) }
        lying.replaceSubrange(148..<156, with: Data((String(sum, radix: 8).leftPadded(to: 6) + "\0 ").utf8))
        #expect(refusal(lying) == "a sparse map's regions do not add up to the data stored")
    }

    @Test func refusesASparseMapOfTooManyRegions() {
        var header = Self.header(name: "disk.raw", type: "S", size: 0)
        header[482] = 1
        header.replaceSubrange(148..<156, with: Data("        ".utf8))
        let sum = header.reduce(0) { $0 + UInt64($1) }
        header.replaceSubrange(148..<156, with: Data((String(sum, radix: 8).leftPadded(to: 6) + "\0 ").utf8))
        var block = Data(repeating: 0, count: 512)
        for index in 0..<21 {
            block.replaceSubrange(index * 24..<index * 24 + 12, with: Data("00000000000\0".utf8))
            block.replaceSubrange(index * 24 + 12..<index * 24 + 24, with: Data("00000000000\0".utf8))
        }
        block[504] = 1
        let count = (65_536 / 21) + 2
        let blocks = Data((0..<count).flatMap { _ in block })
        #expect(refusal(header + blocks) == "a sparse map has more than 65536 regions")
    }

    @Test func readsBase256Sizes() throws {
        var field = Data(repeating: 0, count: 12)
        field[0] = 0x80
        field[8] = 0x01
        field[9] = 0x00
        field[10] = 0x00
        field[11] = 0x00
        #expect(try TarReader.octal(field, 0, 12) == 1 << 24)
    }

    @Test func readsOctalDigitsAloneInANumberField() throws {
        #expect(try TarReader.octal(Data("00000001750\0".utf8), 0, 12) == 0o1750)
        #expect(try TarReader.octal(Data(count: 12), 0, 12) == 0)
        for text in ["+0000001750\0", "-0000000000\0", "+17 ", "00000001790\0"] {
            #expect(throws: ImageError.invalidArchive("bad number field at 0"), "\(text)") {
                try TarReader.octal(Data(text.utf8), 0, text.utf8.count)
            }
        }
    }
}

extension String {
    fileprivate func leftPadded(to width: Int) -> String {
        String(repeating: "0", count: max(0, width - count)) + self
    }
}
