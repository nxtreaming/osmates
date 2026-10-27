import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesImages

// The fixtures come from `Fixtures/make-qcow2-fixtures.sh`, which describes the disks they hold; each expected disk
// below equals what `qemu-img convert -O raw` writes of its fixture (ADR-0090).
@Suite(.timeLimit(.minutes(1))) struct QCOW2ReaderTests {
    static func fixture(_ name: String) throws -> URL {
        try #require(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: "qcow2"))
    }

    static func expectedDisk(size: Int = 2 << 20) -> Data {
        var disk = Data(count: 2 << 20)
        disk.replaceSubrange(0..<4096, with: Data(repeating: 0x41, count: 4096))
        let start = (1 << 20) + 512
        disk.replaceSubrange(start..<start + 8192, with: Data((0..<8192).map { UInt8(($0 * 7 + 3) % 256) }))
        disk.replaceSubrange(disk.count - 4096..<disk.count, with: Data(repeating: 0x5A, count: 4096))
        return disk + Data(count: size - (2 << 20))
    }

    func convert(_ file: URL) throws -> Data {
        let output = FileManager.default.temporaryDirectory.appending(path: "osmates-qcow2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: output) }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        try QCOW2Reader(input).read(into: SparseFileWriter(creating: output))
        return try Data(contentsOf: output)
    }

    func convert(_ name: String) throws -> Data {
        try convert(Self.fixture(name))
    }

    // A copy of a fixture with its bytes changed.
    func patched(_ name: String, _ change: (inout Data) -> Void) throws -> URL {
        var bytes = try Data(contentsOf: Self.fixture(name))
        change(&bytes)
        let copy = FileManager.default.temporaryDirectory.appending(path: "osmates-crafted-\(UUID().uuidString)")
        try bytes.write(to: copy)
        return copy
    }

    func refusal(_ file: URL) -> ImageError? {
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            _ = try convert(file)
            return nil
        } catch let error as ImageError {
            return error
        } catch {
            return .unpackerFailed(String(describing: error))
        }
    }

    static func put64(_ value: UInt64, at offset: Int, in bytes: inout Data) {
        for index in 0..<8 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (56 - 8 * index)) }
    }

    static func put32(_ value: UInt32, at offset: Int, in bytes: inout Data) {
        for index in 0..<4 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (24 - 8 * index)) }
    }

    static func big64(_ bytes: Data, at offset: Int) -> UInt64 {
        bytes[offset..<offset + 8].reduce(0) { $0 << 8 | UInt64($1) }
    }

    @Test func readsVersion3WithCompressedClusters() throws {
        #expect(try convert("v3-compressed") == Self.expectedDisk())
    }

    @Test func readsVersion2WithSmallClusters() throws {
        let input = try FileHandle(forReadingFrom: Self.fixture("v2-4k"))
        defer { try? input.close() }
        let header = try QCOW2Reader(input).header
        #expect(header.version == 2 && header.clusterSize == 4096 && header.size == 2 << 20)
        #expect(try convert("v2-4k") == Self.expectedDisk())
    }

    @Test func readsZeroClustersAsZeros() throws {
        var expected = Self.expectedDisk()
        expected.replaceSubrange(0..<65536, with: Data(count: 65536))
        #expect(try convert("v3-zero") == expected)
    }

    @Test func readsSubclustersOfExtendedL2Entries() throws {
        var expected = Self.expectedDisk()
        expected.replaceSubrange((1536 << 10)..<(1536 << 10) + 4096, with: Data(repeating: 0x33, count: 4096))
        #expect(try convert("extended-l2") == expected)
    }

    // Only allocated subclusters are read: extended-l2's first cluster has 16 KiB at 0x14000, its first eight
    // subclusters of 512 bytes allocated, and its L2 table at 0x10000.
    @Test func readsNoSubclusterItsBitmapLeavesOut() throws {
        var expected = Self.expectedDisk()
        expected.replaceSubrange((1536 << 10)..<(1536 << 10) + 4096, with: Data(repeating: 0x33, count: 4096))
        let unallocated = try patched("extended-l2") { bytes in
            bytes.replaceSubrange(0x15000..<0x15200, with: Data(repeating: 0xEE, count: 512))
        }
        defer { try? FileManager.default.removeItem(at: unallocated) }
        #expect(try convert(unallocated) == expected)

        // The first subcluster reads as zeros, though its host bytes still hold data.
        let zero = try patched("extended-l2") { Self.put64(1 << 32 | 0xFE, at: 0x10008, in: &$0) }
        defer { try? FileManager.default.removeItem(at: zero) }
        var zeroed = expected
        zeroed.replaceSubrange(0..<512, with: Data(count: 512))
        #expect(try convert(zero) == zeroed)

        let both = refusal(try patched("extended-l2") { Self.put64(1 << 32 | 0xFF, at: 0x10008, in: &$0) })
        #expect(both.map { if case .unsupportedImage(.malformed) = $0 { true } else { false } } == true)
    }

    @Test func readsTheActiveStateOfAnImageWithSnapshots() throws {
        var expected = Self.expectedDisk()
        expected.replaceSubrange((64 << 10)..<(64 << 10) + 4096, with: Data(repeating: 0x44, count: 4096))
        #expect(try convert("snapshot") == expected)
    }

    @Test func readsSmallCompressedClustersAndAResizedImage() throws {
        #expect(try convert("v3-4k-compressed") == Self.expectedDisk())
        // qemu-img resize put the grown L1 table at the file's end.
        #expect(try convert("resized") == Self.expectedDisk(size: 4 << 20))
    }

    @Test func refusesWhatItCannotReadWithTheFix() throws {
        #expect(refusal(try patched("with-backing-file") { _ in }) == .unsupportedImage(.qcow2BackingFile))
        #expect(refusal(try patched("zstd") { _ in }) == .unsupportedImage(.qcow2Zstd))
        #expect(refusal(try patched("external-data") { _ in }) == .unsupportedImage(.qcow2ExternalDataFile))
        // LUKS and AES both set the header's encryption method; a set corrupt bit is QEMU's own mark.
        #expect(
            refusal(try patched("v3-compressed") { Self.put32(2, at: 32, in: &$0) })
                == .unsupportedImage(.qcow2Encrypted))
        #expect(refusal(try patched("v3-compressed") { $0[79] |= 0x02 }) == .unsupportedImage(.qcow2Corrupt))
    }

    @Test func refusesCraftedHeaders() throws {
        func malformed(_ error: ImageError?) -> Bool {
            if case .unsupportedImage(.malformed) = error { true } else { false }
        }
        #expect(malformed(refusal(try patched("v3-compressed") { Self.put32(0xFFFF_FFFF, at: 36, in: &$0) })))
        #expect(malformed(refusal(try patched("v3-4k-compressed") { Self.put64(4 << 20, at: 24, in: &$0) })))
        #expect(
            refusal(try patched("v3-compressed") { Self.put64((2048 << 30) + 512, at: 24, in: &$0) })
                == .unsupportedImage(.tooLarge((2048 << 30) + 512)))
        #expect(malformed(refusal(try patched("v3-compressed") { Self.put64((2 << 20) + 1, at: 24, in: &$0) })))
        #expect(malformed(refusal(try patched("v3-compressed") { Self.put32(8, at: 20, in: &$0) })))
        #expect(malformed(refusal(try patched("v3-compressed") { Self.put32(22, at: 20, in: &$0) })))
        #expect(malformed(refusal(try patched("v3-compressed") { Self.put32(100, at: 100, in: &$0) })))
        #expect(malformed(refusal(try patched("v3-compressed") { Self.put64(.max - 7, at: 40, in: &$0) })))
    }

    // v2-4k's L1 table and its one L2 table, which crafted tables point elsewhere.
    func l2Table(_ bytes: Data) -> Int {
        let l1 = Int(Self.big64(bytes, at: 40))
        return Int(Self.big64(bytes, at: l1) & QCOW2Reader.offsetMask)
    }

    @Test func refusesCraftedTables() throws {
        func refused(_ error: ImageError?) -> Bool { error != nil }
        #expect(
            refused(
                refusal(
                    try patched("v2-4k") { bytes in
                        let l1 = Int(Self.big64(bytes, at: 40))
                        Self.put64(Self.big64(bytes, at: l1) + 512, at: l1, in: &bytes)
                    })))
        #expect(
            refused(
                refusal(
                    try patched("v2-4k") { bytes in
                        let l1 = Int(Self.big64(bytes, at: 40))
                        Self.put64(UInt64(bytes.count + 4096) & ~4095, at: l1, in: &bytes)
                    })))
        #expect(
            refusal(
                try patched("v2-4k") { bytes in
                    let l2 = l2Table(bytes)
                    Self.put64(UInt64(bytes.count + 8192) & ~4095, at: l2, in: &bytes)
                }) == .unsupportedImage(.truncated))
    }

    // Overlaps change only what the guest reads (ADR-0090).
    @Test func readsTwoEntriesOfOneClusterAlike() throws {
        let file = try patched("v2-4k") { bytes in
            let l2 = l2Table(bytes)
            bytes.replaceSubrange(l2 + 8..<l2 + 16, with: bytes[l2..<l2 + 8])
        }
        defer { try? FileManager.default.removeItem(at: file) }
        var expected = Self.expectedDisk()
        expected.replaceSubrange(4096..<8192, with: Data(repeating: 0x41, count: 4096))
        #expect(try convert(file) == expected)
    }

    // QEMU's file driver reads zeros past the file's end.
    @Test func readsZerosPastTheEndOfACutCluster() throws {
        let original = try Data(contentsOf: Self.fixture("v2-4k"))
        let l2 = l2Table(original)
        var last: (guest: Int, host: Int) = (0, 0)
        for index in 0..<512 {
            let host = Int(Self.big64(original, at: l2 + index * 8) & QCOW2Reader.offsetMask)
            if host > last.host { last = (index * 4096, host) }
        }
        let file = try patched("v2-4k") { $0 = $0.prefix(last.host + 2048) }
        defer { try? FileManager.default.removeItem(at: file) }
        var expected = Self.expectedDisk()
        expected.replaceSubrange(last.guest + 2048..<last.guest + 4096, with: Data(count: 2048))
        #expect(try convert(file) == expected)
    }

    @Test func countsWhatTheDiskAllocates() throws {
        for (name, clusters) in [("v2-4k", 5), ("v3-compressed", 3), ("v3-zero", 2)] {
            let input = try FileHandle(forReadingFrom: Self.fixture(name))
            defer { try? input.close() }
            let reader = try QCOW2Reader(input)
            #expect(try reader.allocation() == UInt64(clusters * reader.header.clusterSize), "\(name)")
        }
    }

    @Test func readsThroughTheTablesForTheBootCheck() throws {
        let input = try FileHandle(forReadingFrom: Self.fixture("v3-compressed"))
        defer { try? input.close() }
        let reader = try QCOW2Reader(input)
        let start = (1 << 20) + 500
        #expect(try reader.read(at: UInt64(start), count: 9000) == Self.expectedDisk()[start..<start + 9000])
    }

    @Test func refusesAFileThatIsNotQCOW2() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "osmates-not-qcow2-\(UUID().uuidString)")
        try Data(repeating: 0, count: 512).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        #expect(throws: ImageError.invalidArchive("not a qcow2 image")) { try QCOW2Reader(input) }
    }
}
