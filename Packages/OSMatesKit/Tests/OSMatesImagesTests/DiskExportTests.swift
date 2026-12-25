import CryptoKit
import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

// A machine's disk written as RAW or qcow2 version 3 into a file a client opened (ADR-0147 point 8). The disks are
// sparse files of this volume, with data where a test writes it.
@Suite(.timeLimit(.minutes(1))) final class DiskExportTests {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-export-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    // A sparse file of `size` with each block's bytes at its offset, holes elsewhere: APFS fills a gap a write leaves
    // in an extended file, so the sparse writer punches them. Two blocks of 4 KiB in one 64 KiB block make two extents.
    static func sparse(_ url: URL, size: UInt64, blocks: [(UInt64, Data)]) throws {
        let writer = try SparseFileWriter(creating: url)
        for (offset, data) in blocks {
            try writer.write(data, at: offset)
        }
        try writer.finish(size: size)
    }

    func disk(_ name: String = "disk.img", size: UInt64, blocks: [(UInt64, Data)]) throws -> FileHandle {
        let url = root.appending(path: name)
        try Self.sparse(url, size: size, blocks: blocks)
        return try FileHandle(forReadingFrom: url)
    }

    func destination(_ name: String, holding bytes: Data = Data()) throws -> (FileHandle, URL) {
        let url = root.appending(path: name)
        try bytes.write(to: url)
        return (try FileHandle(forUpdating: url), url)
    }

    static func pattern(_ seed: UInt8, count: Int = 65536) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
    }

    @Test func rawSkipsZerosAndPunchesHolesWhereTheVolumeHasThem() async throws {
        let source = try disk(size: 8 << 20, blocks: [(1 << 20, Self.pattern(1)), (6 << 20, Self.pattern(2))])
        defer { try? source.close() }
        let (destination, url) = try destination("out.img", holding: Data(repeating: 0xEE, count: 4096))
        defer { try? destination.close() }
        _ = ftruncate(destination.fileDescriptor, 0)

        let taken = try await DiskExport().write(source, format: .raw, into: destination) { _, _ in }

        let written = try Data(contentsOf: url)
        #expect(written.count == 8 << 20)
        #expect(written.subdata(in: (1 << 20)..<(1 << 20) + 65536) == Self.pattern(1))
        #expect(written.subdata(in: (6 << 20)..<(6 << 20) + 65536) == Self.pattern(2))
        #expect(written.prefix(1 << 20).allSatisfy { $0 == 0 })
        #expect(taken < 1 << 20, "holes where nothing was written")
    }

    // A RAW file on a volume with holes takes its data and at most one gap APFS fills before it is punched.
    @Test func roomFollowsHoleSupport() throws {
        let source = try disk(size: 64 << 20, blocks: [(0, Self.pattern(3))])
        defer { try? source.close() }
        let exporter = DiskExport()
        let holes = try exporter.measure(source, format: .raw, keepsHoles: true)
        let whole = try exporter.measure(source, format: .raw, keepsHoles: false)
        let qcow2 = try exporter.measure(source, format: .qcow2, keepsHoles: false)
        #expect(holes.size == 64 << 20 && holes.needed == 65536 + SparseFileWriter.filledGap)
        #expect(whole.needed == 64 << 20)
        #expect(qcow2.needed > 65536 && qcow2.needed < 1 << 20)
        let (destination, _) = try destination("volume.img")
        defer { try? destination.close() }
        #expect(exporter.isRegularFile(destination))
        let folder = FileHandle(fileDescriptor: open(root.path, O_RDONLY | O_DIRECTORY), closeOnDealloc: true)
        #expect(!exporter.isRegularFile(folder))
        let volume = try exporter.volume(of: destination)
        #expect(volume.keepsHoles && !volume.name.isEmpty && volume.available > 0)
        #expect(
            (volume.largestFile ?? .max) >= MachineConfiguration.maximumDiskSize, "APFS takes any disk OSMates makes")
    }

    // APFS fills a small gap that an extending write skips; the writer punches it at once, so an emptied file never
    // takes more than its data and one such gap.
    @Test func aSkippedGapIsPunchedAsSoonAsItIsWritten() throws {
        let url = root.appending(path: "gaps.img")
        let writer = try SparseFileWriter(creating: url)
        for block in 0..<32 {
            try writer.write(Self.pattern(UInt8(block)), at: UInt64(block) * (2 << 20))
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        #expect(fsync(file.fileDescriptor) == 0)
        var status = stat()
        #expect(fstat(file.fileDescriptor, &status) == 0)
        #expect(UInt64(status.st_blocks) * 512 <= 32 * 65536 + SparseFileWriter.filledGap)
        try writer.finish(size: 64 << 20)
    }

    @Test func aCancelEmptiesTheFile() async throws {
        let source = try disk(size: 64 << 20, blocks: [(0, Self.pattern(4, count: 32 << 20))])
        defer { try? source.close() }
        let (destination, url) = try destination("cancelled.img", holding: Data(repeating: 0xEE, count: 4096))
        defer { try? destination.close() }
        let export = Task { () async throws -> UInt64 in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await DiskExport().write(source, format: .qcow2, into: destination) { _, _ in }
        }
        await #expect(throws: CancellationError.self) { _ = try await export.value }
        #expect(try Data(contentsOf: url).isEmpty)
    }

    @Test func qcow2ReadsBackTheSameDisk() async throws {
        let source = try disk(size: 4 << 20, blocks: [(65536, Self.pattern(5)), (3 << 20, Self.pattern(6))])
        defer { try? source.close() }
        let (destination, url) = try destination("out.qcow2")
        defer { try? destination.close() }

        _ = try await DiskExport().write(source, format: .qcow2, into: destination) { _, _ in }

        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let reader = try QCOW2Reader(file)
        #expect(reader.header.size == 4 << 20 && reader.header.version == 3)
        #expect(try reader.read(at: 65536, count: 65536) == Self.pattern(5))
        #expect(try reader.read(at: 3 << 20, count: 65536) == Self.pattern(6))
        #expect(try reader.read(at: 0, count: 65536) == Data(count: 65536))
    }
}

// OSMates' own qcow2 writer, read back through QCOW2Reader, whose `qcow2` target fuzzes it (ADR-0103 point 7 as
// ADR-0147 amends it).
@Suite(.timeLimit(.minutes(2))) final class QCOW2WriterTests {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-qcow2-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    struct Written {
        var reader: QCOW2Reader
        var url: URL
        var length: UInt64
        // The reader reads through its descriptor, which the handle closes once released.
        var handle: FileHandle
    }

    // The disk's blocks into a sparse RAW, then through the writer into a qcow2 file.
    func written(
        size: UInt64, blocks: [(UInt64, Data)], stop: StopSignal? = nil,
        progress: (UInt64, UInt64) -> Void = { _, _ in }
    ) throws -> Written {
        try written(raw: try raw(size: size, blocks: blocks), size: size, stop: stop, progress: progress)
    }

    func raw(size: UInt64, blocks: [(UInt64, Data)]) throws -> URL {
        let raw = root.appending(path: "\(UUID().uuidString).img")
        try DiskExportTests.sparse(raw, size: size, blocks: blocks)
        return raw
    }

    func written(
        raw: URL, size: UInt64, stop: StopSignal? = nil, progress: (UInt64, UInt64) -> Void = { _, _ in }
    ) throws -> Written {
        let handle = try FileHandle(forReadingFrom: raw)
        defer { try? handle.close() }
        let url = root.appending(path: "\(UUID().uuidString).qcow2")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let destination = try FileHandle(forUpdating: url)
        defer { try? destination.close() }
        let disk = try RawDisk(ImageInput(handle))
        let writer = try QCOW2Writer(handed: destination.fileDescriptor, path: url.path, size: size, stop: stop)
        let length = try writer.write(disk, progress: progress)
        let read = try FileHandle(forReadingFrom: url)
        return Written(reader: try QCOW2Reader(read), url: url, length: length, handle: read)
    }

    static let region = QCOW2Writer.regionSize

    @Test func roundTripsThroughQCOW2Reader() throws {
        let empty = try written(size: 1 << 20, blocks: [])
        #expect(try empty.reader.read(at: 0, count: 1 << 20) == Data(count: 1 << 20))
        #expect(try empty.reader.allocation() == 0)

        let full = DiskExportTests.pattern(7, count: 1 << 20)
        let whole = try written(size: 1 << 20, blocks: [(0, full)])
        #expect(try whole.reader.read(at: 0, count: 1 << 20) == full)

        // Data on both sides of the first and second L2 tables' ends, and none between.
        let edges: [(UInt64, Data)] = [
            (0, DiskExportTests.pattern(1)), (Self.region - 65536, DiskExportTests.pattern(2)),
            (Self.region, DiskExportTests.pattern(3)),
            (2 * Self.region + 4096, DiskExportTests.pattern(4, count: 8192)),
        ]
        let sparse = try written(size: 2 * Self.region + (1 << 20), blocks: edges)
        for (offset, data) in edges {
            #expect(try sparse.reader.read(at: offset, count: data.count) == data, "\(offset)")
        }
        #expect(try sparse.reader.read(at: Self.region / 2, count: 65536) == Data(count: 65536))

        let ragged = try written(
            size: (1 << 20) + 512, blocks: [((1 << 20) - 100, DiskExportTests.pattern(8, count: 612))])
        #expect(ragged.reader.header.size == (1 << 20) + 512)
        #expect(try ragged.reader.read(at: (1 << 20) - 100, count: 612) == DiskExportTests.pattern(8, count: 612))

        let largest = try written(size: QCOW2Writer.largestDisk, blocks: [])
        #expect(largest.reader.header.size == QCOW2Writer.largestDisk && largest.reader.header.l1Size == 4096)
        #expect(try largest.reader.read(at: QCOW2Writer.largestDisk - 65536, count: 65536) == Data(count: 65536))
        #expect(largest.length < 1 << 20)
    }

    // A cut file has no magic, so no reader takes it for a disk.
    @Test func writesItsHeaderLast() throws {
        let stop = StopSignal()
        #expect(throws: CancellationError.self) {
            _ = try written(
                size: 4 << 20, blocks: [(0, DiskExportTests.pattern(1)), (2 << 20, DiskExportTests.pattern(2))],
                stop: stop
            ) { _, _ in stop.raise() }
        }
        let cut = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "qcow2" }
        let head = try Data(contentsOf: try #require(cut)).prefix(4)
        #expect(!head.starts(with: [0x51, 0x46, 0x49, 0xFB]))
        let whole = try written(size: 4 << 20, blocks: [(0, DiskExportTests.pattern(1))])
        #expect(try Data(contentsOf: whole.url).starts(with: [0x51, 0x46, 0x49, 0xFB, 0, 0, 0, 3]))
    }

    // How many times the header, L1, the refcount table and the L1, L2 and refcount table entries point at each of the
    // file's clusters.
    static func references(in file: [UInt8]) -> [Int] {
        func big64(_ at: Int) -> UInt64 { (0..<8).reduce(0) { $0 << 8 | UInt64(file[at + $1]) } }
        func big32(_ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 << 8 | UInt32(file[at + $1]) } }
        let cluster = QCOW2Writer.clusterSize
        var references = [Int](repeating: 0, count: file.count / cluster)
        func point(_ offset: UInt64, clusters: Int = 1) {
            let first = Int(offset & ~QCOW2Writer.copied) / cluster
            for index in first..<first + clusters where index < references.count { references[index] += 1 }
        }
        point(0)
        let l1 = big64(40)
        let l1Entries = Int(big32(36))
        point(l1, clusters: (l1Entries * 8 + cluster - 1) / cluster)
        for index in 0..<l1Entries {
            let l2 = big64(Int(l1) + index * 8) & ~QCOW2Writer.copied
            guard l2 != 0 else { continue }
            point(l2)
            for entry in 0..<cluster / 8 {
                let data = big64(Int(l2) + entry * 8) & ~QCOW2Writer.copied
                if data != 0 { point(data) }
            }
        }
        let table = big64(48)
        let tableClusters = Int(big32(56))
        point(table, clusters: tableClusters)
        for entry in 0..<tableClusters * cluster / 8 {
            let block = big64(Int(table) + entry * 8)
            if block != 0 { point(block) }
        }
        return references
    }

    // Recomputed from the file's own header and tables: every cluster of the file is used once, by its refcount, and
    // pointed at once.
    @Test func refcountsCountEveryUsedCluster() throws {
        let made = try written(
            size: Self.region + (1 << 20),
            blocks: [(0, DiskExportTests.pattern(1)), (Self.region + 65536, DiskExportTests.pattern(2))])
        let file = [UInt8](try Data(contentsOf: made.url))
        #expect(Self.references(in: file).allSatisfy { $0 == 1 })
        func big64(_ at: Int) -> UInt64 { (0..<8).reduce(0) { $0 << 8 | UInt64(file[at + $1]) } }
        func big32(_ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 << 8 | UInt32(file[at + $1]) } }
        let cluster = QCOW2Writer.clusterSize
        #expect(file.count % cluster == 0 && UInt64(file.count) == made.length)
        #expect(big32(96) == 4 && big32(100) == 112 && big64(72) == 0 && big32(60) == 0 && big64(8) == 0)
        let tableOffset = Int(big64(48))
        let tableClusters = Int(big32(56))
        let clusters = file.count / cluster
        var counted = [Int](repeating: 0, count: clusters)
        for entry in 0..<tableClusters * cluster / 8 {
            let block = Int(big64(tableOffset + entry * 8))
            guard block != 0 else { continue }
            for index in 0..<cluster / 2 {
                let count = Int(file[block + index * 2]) << 8 | Int(file[block + index * 2 + 1])
                let clusterIndex = entry * (cluster / 2) + index
                if clusterIndex < clusters {
                    counted[clusterIndex] = count
                } else {
                    #expect(count == 0)
                }
            }
        }
        #expect(counted.allSatisfy { $0 == 1 })
        // Every L1 and L2 entry that is set says its refcount is one and points inside the file.
        let l1 = Int(big64(40))
        for index in 0..<Int(big32(36)) {
            let entry = big64(l1 + index * 8)
            guard entry != 0 else { continue }
            #expect(entry & QCOW2Writer.copied != 0 && Int(entry & ~QCOW2Writer.copied) < file.count)
        }
    }

    // A guest writing out of order, or a hole punched in a block, leaves two extents in one cluster: it is read and
    // placed once, so no cluster leaks and the room counted holds.
    @Test func twoExtentsInOneClusterMakeOneCluster() throws {
        let first = DiskExportTests.pattern(1, count: 4096)
        let second = DiskExportTests.pattern(2, count: 4096)
        let base: UInt64 = 16 << 20
        let size: UInt64 = 32 << 20
        let raw = try raw(size: size, blocks: [(base, first), (base + 32768, second), (base + 65536 + 8192, first)])
        let source = try FileHandle(forReadingFrom: raw)
        defer { try? source.close() }
        let ranges = try RawDisk(ImageInput(source)).allocatedRanges()
        try #require(ranges.count >= 2 && ranges[0].lowerBound / 65536 == ranges[1].lowerBound / 65536, "\(ranges)")
        var reports: [(UInt64, UInt64)] = []

        let made = try written(raw: raw, size: size) { reports.append(($0, $1)) }

        #expect(try QCOW2Writer.clusters(of: RawDisk(ImageInput(source))).ranges == [base..<base + 131072])
        let file = [UInt8](try Data(contentsOf: made.url))
        #expect(Self.references(in: file).allSatisfy { $0 == 1 })
        // Header, L1, two data clusters, one L2 table, the refcount table and one block.
        #expect(made.length == 7 * UInt64(QCOW2Writer.clusterSize))
        #expect(try DiskExport().measure(source, format: .qcow2, keepsHoles: true).needed >= made.length)
        #expect(try made.reader.read(at: base, count: 4096) == first)
        #expect(try made.reader.read(at: base + 4096, count: 28672) == Data(count: 28672))
        #expect(try made.reader.read(at: base + 32768, count: 4096) == second)
        #expect(try made.reader.read(at: base + 65536 + 8192, count: 4096) == first)
        #expect(reports.last.map { $0 == (131072, 131072) } == true && reports.allSatisfy { $0.0 <= $0.1 })
    }

    @Test func countsTheClustersRangesTouch() throws {
        let cluster = UInt64(QCOW2Writer.clusterSize)
        let touched = try QCOW2Writer.clusters(
            of: RangesDisk(
                size: 6 * cluster + 1024,
                ranges: [0..<4096, 32768..<36864, cluster + 4096..<cluster + 8192, 5 * cluster..<6 * cluster + 512]))
        #expect(touched.ranges == [0..<2 * cluster, 5 * cluster..<6 * cluster + 1024])
        #expect(touched.bytes == 3 * cluster + 1024)
    }

    @Test func boundsTheSize() throws {
        #expect(throws: ImageError.self) {
            _ = try QCOW2Writer(handed: -1, path: "x", size: QCOW2Writer.largestDisk + 512)
        }
        #expect(throws: ImageError.self) { _ = try QCOW2Writer(handed: -1, path: "x", size: 0) }
        #expect(QCOW2Writer.l1Size(for: QCOW2Writer.largestDisk) == 4096)
        #expect(QCOW2Writer.needed(size: 1 << 30, data: 0) >= 3 * UInt64(QCOW2Writer.clusterSize))
    }
}

private final class RangesDisk: VirtualDisk {
    let size: UInt64
    private let ranges: [Range<UInt64>]

    init(size: UInt64, ranges: [Range<UInt64>]) {
        self.size = size
        self.ranges = ranges
    }

    func read(at offset: UInt64, count: Int) throws -> Data { Data(count: count) }

    func forEachAllocatedRange(_ body: (Range<UInt64>) throws -> Void) throws {
        try ranges.forEach(body)
    }
}

// The host cross-check (ADR-0147): Homebrew's qemu-img checks a qcow2 export, finds no errors and no leaks, and reads
// it back to the source's bytes; the RAW export is the source's bytes. A 4,100 MiB disk spans several L2 tables, with
// two extents in one cluster beside each patterned MiB. OSMATES_EXPORT_CROSSCHECK=1 runs it, as it writes and hashes
// gigabytes.
@Suite(
    .enabled(
        if: ProcessInfo.processInfo.environment["OSMATES_EXPORT_CROSSCHECK"] == "1"
            && FileManager.default.fileExists(atPath: ImportCrossCheck.qemuImg.path),
        "Set OSMATES_EXPORT_CROSSCHECK=1 with Homebrew's qemu-img."))
final class ExportCrossCheckTests {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-export-crosscheck-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    // A disk of gigabytes, within the test's limit.
    func qemuImg(_ arguments: [String]) async throws -> (Int32, String) {
        let ran = try await HostTool.run(
            ImportCrossCheck.qemuImg.path, arguments, errorsInOutput: true, within: .seconds(9 * 60))
        return (ran.status, String(decoding: ran.output, as: UTF8.self))
    }

    @Test(.timeLimit(.minutes(10))) func qemuChecksAndReadsWhatTheExportWrote() async throws {
        let size: UInt64 = 4100 << 20
        let source = root.appending(path: "disk.img")
        var blocks: [(UInt64, Data)] = []
        var offset: UInt64 = 0
        var seed: UInt8 = 1
        // A patterned 1 MiB every 97 MiB, crossing the L2 tables' 512 MiB edges unevenly, then two 4 KiB blocks in the
        // next cluster, as two extents.
        while offset + (2 << 20) <= size {
            blocks.append((offset, DiskExportTests.pattern(seed, count: 1 << 20)))
            blocks.append((offset + (1 << 20) + 12288, DiskExportTests.pattern(seed &+ 128, count: 4096)))
            blocks.append((offset + (1 << 20) + 40960, DiskExportTests.pattern(seed &+ 64, count: 4096)))
            offset += 97 << 20
            seed &+= 1
        }
        try DiskExportTests.sparse(source, size: size, blocks: blocks)
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        let expected = try ImportCrossCheckTests.sha256(of: source)

        for format in DiskExportFormat.allCases {
            let output = root.appending(path: "out.\(format.rawValue)")
            FileManager.default.createFile(atPath: output.path, contents: nil)
            let destination = try FileHandle(forUpdating: output)
            let started = ContinuousClock.now
            _ = try await DiskExport().write(handle, format: format, into: destination) { _, _ in }
            try destination.close()
            print(
                "Disk export cross-check: \(format.rawValue) export of \(size >> 20) MiB in \(ContinuousClock.now - started)"
            )
            switch format {
            case .raw:
                #expect(try ImportCrossCheckTests.sha256(of: output) == expected)
            case .qcow2:
                let (status, said) = try await qemuImg(["check", "-f", "qcow2", output.path])
                print("Disk export cross-check: qemu-img check: \(said)")
                #expect(status == 0 && said.contains("No errors were found") && !said.contains("leaked"))
                let back = root.appending(path: "back.raw")
                let (converted, _) = try await qemuImg(["convert", "-f", "qcow2", "-O", "raw", output.path, back.path])
                #expect(converted == 0)
                #expect(try ImportCrossCheckTests.sha256(of: back) == expected)
            }
            try? FileManager.default.removeItem(at: output)
        }
    }
}
