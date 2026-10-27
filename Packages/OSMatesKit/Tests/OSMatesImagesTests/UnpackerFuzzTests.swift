import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

// 20,000 seeded mutations of qcow2, tar and xz input, each of which ends in a disk or an error, never a trap, with what
// it wrote under the limit (ADR-0090).
@Suite(.timeLimit(.minutes(3))) struct UnpackerFuzzTests {
    static let limit: UInt64 = 16 << 20
    static let rounds = 5000

    // SplitMix64, so that a failure names a seed that repeats it.
    struct Random {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var value = state
            value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
            value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
            return value ^ (value >> 31)
        }

        mutating func below(_ bound: Int) -> Int {
            Int(next() % UInt64(max(bound, 1)))
        }
    }

    // A 2 MiB disk a new machine starts.
    static let disk: Data = {
        let esp = SyntheticDisk.fat(
            sectors: 2048, kind: .fat12, files: [SyntheticDisk.arm64Loader], sectorsPerCluster: 1
        ).bytes
        return SyntheticDisk.gpt(
            size: 2 << 20, partitions: [SyntheticDisk.Partition(type: PartitionType.efiSystem, start: 64, volume: esp)])
    }()

    static func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: try #require(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: "qcow2")))
    }

    func mutate(_ data: Data, in ranges: [Range<Int>], _ random: inout Random) -> Data {
        var data = data
        for _ in 0..<1 + random.below(8) {
            let range = ranges[random.below(ranges.count)]
            let offset = range.lowerBound + random.below(range.count)
            data[offset] = UInt8(truncatingIfNeeded: random.next())
        }
        return data
    }

    func run(_ input: Data, at folder: URL) throws {
        let file = folder.appending(path: "input")
        try input.write(to: file)
        let output = folder.appending(path: ImageUnpacker.diskName)
        try? FileManager.default.removeItem(at: output)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        _ = try? ImageUnpacker.unpack(
            handle, into: folder, options: ImageUnpacker.Options(format: nil, limit: Self.limit, check: false),
            diskutil: URL(filePath: "/usr/bin/false"), stop: StopSignal())
        var status = stat()
        if stat(output.path, &status) == 0 {
            #expect(UInt64(status.st_blocks) * 512 <= Self.limit + (1 << 20))
            #expect(UInt64(status.st_size) <= MachineConfiguration.maximumDiskSize)
        }
    }

    func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-fuzz-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    // The header, the L1 table and the first L2 table of each fixture.
    @Test(arguments: [("v2-4k", UInt64(1)), ("v3-4k-compressed", 2), ("extended-l2", 3)])
    func mutatesQCOW2Tables(name: String, seed: UInt64) throws {
        let image = try Self.fixture(name)
        let l1 = Int(image[40..<48].reduce(0) { $0 << 8 | UInt64($1) })
        let l2 = Int(image[l1..<l1 + 8].reduce(0) { $0 << 8 | UInt64($1) } & QCOW2Reader.offsetMask)
        let cluster = 1 << Int(image[20..<24].reduce(0) { $0 << 8 | UInt32($1) })
        let ranges = [0..<112, l1..<min(l1 + 64, image.count), l2..<min(l2 + cluster, image.count)]
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var random = Random(state: seed)
        for _ in 0..<Self.rounds * 2 / 3 {
            try run(mutate(image, in: ranges, &random), at: folder)
        }
    }

    // Tar headers and sparse maps, mutated before compression.
    @Test func mutatesTarHeadersAndSparseMaps() throws {
        let tar = SyntheticImages.gnuSparseTar(name: "disk.raw", disk: Self.disk)
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var random = Random(state: 4)
        for _ in 0..<Self.rounds {
            try run(try SyntheticImages.xz(mutate(tar, in: [0..<1024], &random)), at: folder)
        }
    }

    @Test func mutatesTheXZStream() throws {
        let xz = try SyntheticImages.xz(Self.disk)
        let folder = try folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        var random = Random(state: 5)
        for _ in 0..<Self.rounds {
            try run(mutate(xz, in: [6..<xz.count], &random), at: folder)
        }
    }
}
