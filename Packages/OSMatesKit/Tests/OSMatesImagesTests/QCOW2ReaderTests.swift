import Foundation
import Testing

@testable import OSMatesImages

/// The fixtures come from `Fixtures/make-qcow2-fixtures.sh`, which describes the disk they hold.
@Suite struct QCOW2ReaderTests {
    static func fixture(_ name: String) throws -> URL {
        try #require(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: "qcow2"))
    }

    /// The disk the fixtures hold.
    static func expectedDisk() -> Data {
        var disk = Data(count: 2 << 20)
        disk.replaceSubrange(0..<4096, with: Data(repeating: 0x41, count: 4096))
        let start = (1 << 20) + 512
        disk.replaceSubrange(start..<start + 8192, with: Data((0..<8192).map { UInt8(($0 * 7 + 3) % 256) }))
        disk.replaceSubrange(disk.count - 4096..<disk.count, with: Data(repeating: 0x5A, count: 4096))
        return disk
    }

    func convert(_ name: String) throws -> Data {
        let output = FileManager.default.temporaryDirectory.appending(path: "osmates-qcow2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: output) }
        let input = try FileHandle(forReadingFrom: Self.fixture(name))
        defer { try? input.close() }
        try QCOW2Reader(input).read(into: SparseFileWriter(creating: output))
        return try Data(contentsOf: output)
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

    @Test func refusesAnImageWithABackingFile() throws {
        let input = try FileHandle(forReadingFrom: Self.fixture("with-backing-file"))
        defer { try? input.close() }
        #expect(throws: ImageError.invalidArchive("qcow2 images with a backing file are not supported")) {
            try QCOW2Reader(input)
        }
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
