import Foundation
import OSMatesDomain
import OSMatesTesting

@testable import OSMatesImages

// The unpacker as `osmatesd --unpack-image` runs it, in a folder of the child's own: each input ends in a disk or an
// error, never a trap, with what it wrote within the limit and a size a machine may have (ADR-0090, ADR-0103).
enum UnpackerFuzz {
    static let limit: UInt64 = 16 << 20

    static let folder: URL = {
        let folder = FileManager.default.temporaryDirectory.appending(
            path: "osmates-unpack-fuzz-\(getpid())", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    static func unpack(_ input: [UInt8]) {
        let file = folder.appending(path: "input")
        let output = folder.appending(path: ImageUnpacker.diskName)
        try? FileManager.default.removeItem(at: output)
        guard (try? Data(input).write(to: file)) != nil, let handle = try? FileHandle(forReadingFrom: file) else {
            fatalError("unpacker: the input could not be written")
        }
        defer { try? handle.close() }
        _ = try? ImageUnpacker.unpack(
            handle, into: folder, options: ImageUnpacker.Options(format: nil, limit: limit, check: false),
            diskutil: URL(filePath: "/usr/bin/false"), stop: StopSignal())
        var status = stat()
        guard stat(output.path, &status) == 0 else { return }
        guard UInt64(status.st_blocks) * 512 <= limit + (1 << 20) else {
            fatalError("unpacker: \(UInt64(status.st_blocks) * 512) bytes written past the limit")
        }
        guard UInt64(status.st_size) <= MachineConfiguration.maximumDiskSize else {
            fatalError("unpacker: a disk of \(status.st_size) bytes")
        }
    }

    // A 2 MiB disk a new machine starts, as the sparse tar and the xz stream carry it.
    static let disk: Data = {
        let esp = SyntheticDisk.fat(
            sectors: 2048, kind: .fat12, files: [SyntheticDisk.arm64Loader], sectorsPerCluster: 1
        ).bytes
        return SyntheticDisk.gpt(
            size: 2 << 20, partitions: [SyntheticDisk.Partition(type: PartitionType.efiSystem, start: 64, volume: esp)])
    }()
}

// The three qcow2 fixtures, each patched in its header, its L1 table, its first L2 table or anywhere.
enum QCOW2Fuzz {
    struct Built {
        var image: [UInt8]
        var regions: [Range<Int>]
    }

    static let names = ["v2-4k", "v3-4k-compressed", "extended-l2"]

    static let built: [Built] = names.compactMap { name in
        guard let url = Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: "qcow2"),
            let image = try? [UInt8](Data(contentsOf: url))
        else { return nil }
        let l1 = Int(image[40..<48].reduce(0) { $0 << 8 | UInt64($1) })
        let l2 = Int(image[l1..<l1 + 8].reduce(0) { $0 << 8 | UInt64($1) } & QCOW2Reader.offsetMask)
        let cluster = 1 << Int(image[20..<24].reduce(0) { $0 << 8 | UInt32($1) })
        let regions = [
            0..<112, l1..<min(l1 + 64, image.count), l2..<min(l2 + cluster, image.count), 0..<image.count,
        ]
        return Built(image: image, regions: regions)
    }

    static let target = FuzzTarget(
        name: "qcow2", maximumSize: 1024, testMutations: 10_000,
        words: [0, 1, 2, 3, 9, 12, 16, 21, 512, 4096, 65536, 0x8000_0000_0000_0000, 0x4000_0000_0000_0000],
        tokens: [[0x51, 0x46, 0x49, 0xFB]],
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        guard !built.isEmpty else { fatalError("qcow2: no fixtures") }
        let made = built[input.choice(built.count)]
        var image = made.image
        input.patch(&image, regions: made.regions)
        UnpackerFuzz.unpack(image)
    }

    static var seeds: [FuzzSeed] {
        names.indices.map { index in
            var program = FuzzProgram()
            program.choice(index, of: names.count)
            return FuzzSeed(names[index], program.bytes)
        }
    }
}

// A GNU sparse tar of the disk, patched in its first 1,024 bytes, its headers and sparse map, then compressed.
enum TarFuzz {
    static let tar = [UInt8](SyntheticImages.gnuSparseTar(name: "disk.raw", disk: UnpackerFuzz.disk))

    static let target = FuzzTarget(
        name: "tar", maximumSize: 1024, testMutations: 5000,
        words: [0, 1, 512, 0o777, 0x7FFF_FFFF],
        tokens: ["ustar\u{0}00", "ustar  \u{0}", "GNU.sparse", "disk.raw", "S", "0"].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        var tar = tar
        input.patch(&tar, regions: [0..<1024])
        guard let xz = try? SyntheticImages.xz(Data(tar)) else { fatalError("tar: the tar did not compress") }
        UnpackerFuzz.unpack([UInt8](xz))
    }

    // The tar whole, and with a plus for its checksum's leading zero, which leaves the sum as it was.
    static var seeds: [FuzzSeed] {
        var signed = FuzzProgram()
        signed.patch(region: 0, of: 1, offset: 148, Array("+".utf8))
        return [FuzzSeed("sparse", []), FuzzSeed("signed-checksum", signed.bytes)]
    }
}

// The disk's xz stream, patched past its magic.
enum XZFuzz {
    static let stream = (try? [UInt8](SyntheticImages.xz(UnpackerFuzz.disk))) ?? []

    static let target = FuzzTarget(
        name: "xz", maximumSize: 1024, testMutations: 5000,
        words: [0, 1, 0xFF, 0xFFFF_FFFF],
        tokens: [[0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00], Array("YZ".utf8)],
        seeds: [FuzzSeed("stream", [])]
    ) { bytes in
        var input = FuzzInput(bytes)
        guard !stream.isEmpty else { fatalError("xz: no stream") }
        var stream = stream
        input.patch(&stream, regions: [6..<stream.count])
        UnpackerFuzz.unpack(stream)
    }
}
