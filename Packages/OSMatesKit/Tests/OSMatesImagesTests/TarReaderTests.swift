import Foundation
import Testing

@testable import OSMatesImages

@Suite struct TarReaderTests {
    /// A GNU sparse entry (type `S`), built the way GNU tar writes one: the regions in the header, the stored data
    /// back to back, then padding to a whole block.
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

    @Test func readsBase256Sizes() throws {
        var field = Data(repeating: 0, count: 12)
        field[0] = 0x80
        field[8] = 0x01
        field[9] = 0x00
        field[10] = 0x00
        field[11] = 0x00
        #expect(try TarReader.octal(field, 0, 12) == 1 << 24)
    }
}

extension String {
    fileprivate func leftPadded(to width: Int) -> String {
        String(repeating: "0", count: max(0, width - count)) + self
    }
}
