import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

// The fixtures come from scripts/test/make-import-fixtures.sh, whose checksums.txt holds the SHA-256 of what
// `qemu-img convert -O raw` writes of each; the others from ImportFixtures' writers (ADR-0117).
@Suite(.timeLimit(.minutes(1))) struct VMDKReaderTests {
    static var fixtures: URL {
        get throws {
            try #require(Bundle.module.url(forResource: "Fixtures/import", withExtension: nil))
        }
    }

    static func checksums() throws -> [String: String] {
        let text = try String(contentsOf: fixtures.appending(path: "checksums.txt"), encoding: .utf8)
        return Dictionary(
            uniqueKeysWithValues: text.split(separator: "\n").map {
                let parts = $0.split(separator: " ")
                return (String(parts[0]), String(parts[1]))
            })
    }

    // The fixtures' folder as a client hands it.
    func folder() throws -> ImportTestFolder {
        let folder = try ImportTestFolder()
        for name in try FileManager.default.contentsOfDirectory(atPath: Self.fixtures.path)
        where name != "checksums.txt" {
            try folder.write(name, Data(contentsOf: Self.fixtures.appending(path: name)))
        }
        return folder
    }

    @Test(arguments: ["sparse.vmdk", "flat.vmdk", "split.vmdk", "split-flat.vmdk", "stream.vmdk", "delta.vmdk"])
    func readsWhatQEMUWrote(_ name: String) throws {
        let folder = try folder()
        let disk = try VMDKDisk(top: name, files: folder.named())
        #expect(try disk.sha256() == Self.checksums()[name])
    }

    @Test func readsTheCompressedQCOW2() throws {
        let folder = try folder()
        let files = try folder.named()
        let disk = try #require(try MachineImportSurveyor.open("compressed.qcow2", files).0.reader as? QCOW2Reader)
        #expect(try disk.sha256() == Self.checksums()["compressed.qcow2"])
    }

    @Test func namesItsFormatAndChain() throws {
        let folder = try folder()
        let files = try folder.named()
        let formats: [String: ImportFormat] = [
            "sparse.vmdk": .vmdkSparse, "flat.vmdk": .vmdkFlat, "split.vmdk": .vmdkSplitSparse,
            "split-flat.vmdk": .vmdkSplitFlat, "stream.vmdk": .vmdkStream, "delta.vmdk": .vmdkSparse,
        ]
        for (name, format) in formats {
            let disk = try VMDKDisk(top: name, files: files)
            #expect(disk.format == format, "\(name)")
            #expect(disk.snapshotsBelow == (name == "delta.vmdk" ? 1 : 0), "\(name)")
            #expect(disk.sparseOnly == !name.contains("flat"), "\(name)")
        }
    }

    @Test func theStreamWithItsDirectoryAtTheEndReadsTheSame() throws {
        let disk = ImportFixtures.patterned()
        var options = ImportFixtures.SparseOptions()
        options.compressed = true
        options.gdAtEnd = true
        let folder = try ImportTestFolder()
        try folder.write("stream.vmdk", ImportFixtures.sparseVMDK(disk, name: "stream.vmdk", options))
        let read = try VMDKDisk(top: "stream.vmdk", files: folder.named())
        #expect(try read.contents() == disk)
        #expect(read.format == .vmdkStream)
    }

    @Test func aZeroedGrainReadsZerosOverItsParent() throws {
        let base = ImportFixtures.patterned()
        var child = ImportFixtures.SparseOptions()
        child.cid = 0x2222_2222
        child.parentCID = 0x1234_5678
        child.parentHint = "base.vmdk"
        child.zeroedGrains = [0]
        child.grains = []
        let folder = try ImportTestFolder()
        try folder.write("base.vmdk", ImportFixtures.sparseVMDK(base, name: "base.vmdk"))
        try folder.write("child.vmdk", ImportFixtures.sparseVMDK(base, name: "child.vmdk", child))
        let disk = try VMDKDisk(top: "child.vmdk", files: folder.named())
        var expected = base
        expected.replaceSubrange(0..<65536, with: Data(count: 65536))
        #expect(try disk.contents() == expected)
    }

    @Test func allocatedRangesAreTheUnionOfTheChainsGrains() throws {
        let base = ImportFixtures.patterned()
        var child = ImportFixtures.SparseOptions()
        child.cid = 0x2222_2222
        child.parentCID = 0x1234_5678
        child.parentHint = "base.vmdk"
        child.grains = [8]
        let folder = try ImportTestFolder()
        try folder.write("base.vmdk", ImportFixtures.sparseVMDK(base, name: "base.vmdk"))
        try folder.write("child.vmdk", ImportFixtures.sparseVMDK(base, name: "child.vmdk", child))
        let disk = try VMDKDisk(top: "child.vmdk", files: folder.named())
        let grain: UInt64 = 65536
        #expect(
            try disk.allocatedRanges() == [
                0..<grain, 8 * grain..<9 * grain, 16 * grain..<17 * grain, (2 << 20) - grain..<(2 << 20),
            ])
    }

    @Test func anUncleanShutdownIsStillOpen() throws {
        var options = ImportFixtures.SparseOptions()
        options.uncleanShutdown = true
        let folder = try ImportTestFolder()
        try folder.write(
            "disk.vmdk", ImportFixtures.sparseVMDK(SyntheticDisk.windowsDisk(), name: "disk.vmdk", options))
        #expect(try folder.refusal(chosen: "disk.vmdk") == .stillOpen(file: "disk.vmdk"))
    }

    // Each damage a sparse extent can carry, as its own refusal.
    @Test func damageIsMalformed() throws {
        let disk = ImportFixtures.patterned()
        var compressed = ImportFixtures.SparseOptions()
        compressed.compressed = true
        let stream = ImportFixtures.sparseVMDK(disk, name: "disk.vmdk", compressed)
        let sparse = ImportFixtures.sparseVMDK(disk, name: "disk.vmdk")
        func refusal(_ bytes: Data) throws -> ImportProblem? {
            let folder = try ImportTestFolder()
            try folder.write("disk.vmdk", bytes)
            do {
                _ = try VMDKDisk(top: "disk.vmdk", files: folder.named()).contents()
                return nil
            } catch let problem as ImportProblem {
                return problem
            }
        }
        var lineEnds = sparse
        lineEnds[75] = 0x0A
        #expect(try refusal(lineEnds) == .malformed(.vmdkHeader))
        let firstGrain = Self.firstGrainSector(of: stream)
        var marker = stream
        marker[firstGrain * 512] ^= 0x01
        #expect(try refusal(marker) == .malformed(.compressedGrain))
        var header = stream
        header[firstGrain * 512 + 12] = 0x79
        #expect(try refusal(header) == .malformed(.compressedGrain))
        var adler = stream
        let length = Int(LittleEndian.read32([UInt8](stream), firstGrain * 512 + 8))
        adler[firstGrain * 512 + 12 + length - 1] ^= 0xFF
        #expect(try refusal(adler) == .malformed(.compressedGrain))
        var directory = sparse
        let gd = Int(LittleEndian.read64([UInt8](sparse), 56)) * 512
        ImportFixtures.put(&directory, UInt32(0x00FF_FFFF), at: gd)
        #expect(try refusal(directory) == .malformed(.grainTable))
        // A grain whose DEFLATE gives more than a grain, its marker, header and Adler-32 all right.
        var longer = stream
        let grainBytes = 128 * 512
        let packed = ImportFixtures.zlib(Data(count: grainBytes + 512))
        try #require(12 + packed.count <= 512)
        ImportFixtures.put(&longer, UInt32(packed.count), at: firstGrain * 512 + 8)
        longer.replaceSubrange(firstGrain * 512 + 12..<firstGrain * 512 + 12 + packed.count, with: packed)
        #expect(try refusal(longer) == .malformed(.compressedGrain))
    }

    static func firstGrainSector(of stream: Data) -> Int {
        let bytes = [UInt8](stream)
        let gd = Int(LittleEndian.read64(bytes, 56))
        let table = Int(LittleEndian.read32(bytes, gd * 512))
        return Int(LittleEndian.read32(bytes, table * 512))
    }

    @Test func aGrainPastTheFilesEndReadsZeros() throws {
        let disk = ImportFixtures.patterned()
        var bytes = ImportFixtures.sparseVMDK(disk, name: "disk.vmdk")
        // The second half of the last grain's data cut off: grains follow in order, so it ends the file.
        let grain = 128 * 512
        bytes.removeLast(grain / 2)
        let folder = try ImportTestFolder()
        try folder.write("disk.vmdk", bytes)
        let read = try VMDKDisk(top: "disk.vmdk", files: folder.named()).contents()
        let last = try #require(
            (0..<disk.count / grain).last { disk[$0 * grain..<($0 + 1) * grain].contains { $0 != 0 } })
        var expected = disk
        expected.replaceSubrange(last * grain + grain / 2..<(last + 1) * grain, with: Data(count: grain / 2))
        #expect(read == expected)
    }

    // Two sparse extents, a flat one and a zero one: every read that crosses from one into the next.
    @Test func readsADiskOfMixedExtentsAcrossTheirBoundaries() throws {
        let quarter = 1 << 20
        var disk = Data(count: 4 * quarter)
        func fill(_ range: Range<Int>, _ seed: UInt8) {
            for index in range { disk[index] = UInt8(truncatingIfNeeded: index &* 31) ^ seed | 1 }
        }
        fill(quarter - 4096..<quarter + 4096, 1)
        fill(2 * quarter - 4096..<2 * quarter, 2)
        fill(3 * quarter..<3 * quarter + 4096, 3)
        fill(4 * quarter - 512..<4 * quarter, 4)
        let folder = try ImportTestFolder()
        for (name, data) in ImportFixtures.mixedExtentsVMDK(disk, name: "mixed.vmdk") {
            try folder.write(name, data)
        }
        let read = try VMDKDisk(top: "mixed.vmdk", files: folder.named())
        #expect(read.size == UInt64(disk.count))
        #expect(try read.contents() == disk)
        for (start, count) in [(quarter - 1000, 2000), (2 * quarter - 100, quarter + 200), (quarter / 2, 3 * quarter)] {
            #expect(
                try read.read(at: UInt64(start), count: count) == disk.subdata(in: start..<start + count),
                "\(start)")
        }
        let ranges = try read.allocatedRanges()
        #expect(ranges.allSatisfy { $0.upperBound <= UInt64(disk.count) })
        #expect(
            ranges.contains { $0.contains(UInt64(quarter + 10)) }
                && !ranges.contains { $0.contains(UInt64(2 * quarter + 10)) })
    }

    @Test func aFlatExtentPastTheLargestOffsetIsRefused() throws {
        let folder = try ImportTestFolder()
        try folder.write(
            "disk.vmdk",
            Data(
                """
                # Disk DescriptorFile
                version=1
                CID=12345678
                parentCID=ffffffff
                createType="monolithicFlat"
                RW 4096 FLAT "disk-flat.vmdk" \(UInt64.max / 512)

                """.utf8))
        try folder.write("disk-flat.vmdk", Data(count: 4096))
        #expect(throws: ImportProblem.malformed(.extentSizes)) {
            try VMDKDisk(top: "disk.vmdk", files: folder.named())
        }
    }

    @Test func aMissingExtentIsAMissingFile() throws {
        let folder = try ImportTestFolder()
        let (descriptor, _) = ImportFixtures.flatVMDK(ImportFixtures.patterned(), flatName: "disk-flat.vmdk")
        try folder.write("disk.vmdk", descriptor)
        #expect(throws: ImportProblem.missingFile("disk-flat.vmdk")) {
            try VMDKDisk(top: "disk.vmdk", files: folder.named())
        }
    }

    @Test func parentsAreFoundByHintAndCID() throws {
        let base = ImportFixtures.patterned()
        func child(_ hint: String, parentCID: UInt32 = 0x1234_5678) -> Data {
            var options = ImportFixtures.SparseOptions()
            options.cid = 0x2222_2222
            options.parentCID = parentCID
            options.parentHint = hint
            options.grains = []
            return ImportFixtures.sparseVMDK(base, name: "child.vmdk", options)
        }
        let folder = try ImportTestFolder()
        try folder.write("base.vmdk", ImportFixtures.sparseVMDK(base, name: "base.vmdk"))
        try folder.write("child.vmdk", child("\(folder.root.path)/base.vmdk"))
        #expect(try VMDKDisk(top: "child.vmdk", files: folder.named()).contents() == base)
        try folder.write("child.vmdk", child("/Volumes/Elsewhere/base.vmdk"))
        #expect(try VMDKDisk(top: "child.vmdk", files: folder.named()).contents() == base)
        try folder.write("child.vmdk", child("/Volumes/Elsewhere/base.vmdk", parentCID: 0x9999_9999))
        #expect(throws: ImportProblem.outsideFolder(file: "base.vmdk")) {
            try VMDKDisk(top: "child.vmdk", files: folder.named())
        }
        try folder.write("child.vmdk", child("base.vmdk", parentCID: 0x9999_9999))
        #expect(throws: ImportProblem.malformed(.chain)) {
            try VMDKDisk(top: "child.vmdk", files: folder.named())
        }
    }

    @Test func aCycleAndAChainDeeperThan32AreRefused() throws {
        let disk = ImportFixtures.patterned(size: 1 << 20)
        let folder = try ImportTestFolder()
        func layer(_ index: Int, parent: Int?) -> Data {
            var options = ImportFixtures.SparseOptions()
            options.cid = UInt32(index + 1)
            options.parentCID = parent.map { UInt32($0 + 1) } ?? 0xFFFF_FFFF
            options.parentHint = parent.map { "d\($0).vmdk" }
            options.grains = []
            return ImportFixtures.sparseVMDK(disk, name: "d\(index).vmdk", options)
        }
        try folder.write("d0.vmdk", layer(0, parent: 1))
        try folder.write("d1.vmdk", layer(1, parent: 0))
        #expect(throws: ImportProblem.malformed(.chain)) { try VMDKDisk(top: "d0.vmdk", files: folder.named()) }
        // 32 layers are read, and a 33rd is one too many.
        let deep = try ImportTestFolder()
        for index in 0...32 {
            try deep.write("d\(index).vmdk", layer(index, parent: index == 32 ? nil : index + 1))
        }
        #expect(throws: ImportProblem.malformed(.chain)) { try VMDKDisk(top: "d0.vmdk", files: deep.named()) }
        #expect(try VMDKDisk(top: "d1.vmdk", files: deep.named()).snapshotsBelow == 31)
    }
}

// The committed fixtures stay small, and only the qemu-img that made them remakes them (ADR-0117).
@Suite(.timeLimit(.minutes(1))) struct ImportFixtureFilesTests {
    static let source = URL(filePath: #filePath).deletingLastPathComponent()
    static let script = source.appending(path: "../../../../scripts/test/make-import-fixtures.sh").standardized

    @Test func noFixtureIsLargerThan4MiB() throws {
        let folder = Self.source.appending(path: "Fixtures/import", directoryHint: .isDirectory)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(!names.isEmpty)
        for name in names {
            let size = try folder.appending(path: name).resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            #expect(size <= 4 << 20, "\(name) is \(size) bytes")
        }
    }

    @Test func theScriptRefusesAnotherQEMUImgMajorVersion() async throws {
        let work = FileManager.default.temporaryDirectory.appending(
            path: "osmates-fixtures-\(UUID().uuidString)", directoryHint: .isDirectory)
        let tools = work.appending(path: "bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let fake = tools.appending(path: "qemu-img")
        try Data("#!/bin/sh\necho 'qemu-img version 10.2.0'\n".utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)

        let script = try await HostTool.run(
            "/bin/sh", [Self.script.path, work.appending(path: "out").path],
            environment: ["PATH": "\(tools.path):/usr/bin:/bin"])
        let said = String(decoding: script.errors, as: UTF8.self)
        #expect(script.status == 1, "\(said)")
        #expect(said.contains("this is version 10"), "\(said)")
        #expect(!FileManager.default.fileExists(atPath: work.appending(path: "out").path))
    }
}

// The host cross-check (ADR-0117): OSMATES_IMPORT_CROSSCHECK names a folder outside the repository that
// scripts/test/make-import-fixtures.sh made with a larger disk. Each image converts here, as the import child writes
// disk.img, to the bytes `qemu-img convert -O raw` gave, and ImportFixtures' expanding image of one of them reads back
// the same through QEMU's reader of that format.
enum ImportCrossCheck {
    static let folder = ProcessInfo.processInfo.environment["OSMATES_IMPORT_CROSSCHECK"].map {
        URL(filePath: $0, directoryHint: .isDirectory)
    }
    static let qemuImg = URL(filePath: "/opt/homebrew/bin/qemu-img")
}

@Suite(.enabled(if: ImportCrossCheck.folder != nil, "Set OSMATES_IMPORT_CROSSCHECK to a folder the script made."))
struct ImportCrossCheckTests {
    static let folder = ImportCrossCheck.folder
    static let qemuImg = ImportCrossCheck.qemuImg

    static func named(_ folder: URL) throws -> (files: NamedFiles, handles: [FileHandle]) {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter {
            $0.hasSuffix(".vmdk") || $0.hasSuffix(".qcow2")
        }.sorted()
        var inputs: [String: ImageInput] = [:]
        var handles: [FileHandle] = []
        // ImageInput reads through the descriptor alone, which a FileHandle closes once released.
        for name in names {
            let handle = try FileHandle(forReadingFrom: folder.appending(path: name))
            handles.append(handle)
            inputs[name] = try ImageInput(handle)
        }
        let files = NamedFiles(
            folder: folder.path, sourceName: folder.lastPathComponent, chosen: nil, entries: names, inputs: inputs)
        return (files, handles)
    }

    static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 4 << 20), !data.isEmpty {
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    @Test(.timeLimit(.minutes(10))) func everyImageConvertsToWhatQEMUConvertsItTo() throws {
        let folder = try #require(Self.folder)
        let (files, handles) = try Self.named(folder)
        defer { for handle in handles { try? handle.close() } }
        let text = try String(contentsOf: folder.appending(path: "checksums.txt"), encoding: .utf8)
        let output = FileManager.default.temporaryDirectory.appending(path: "osmates-crosscheck-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: output) }
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ")
            let name = String(parts[0])
            try? FileManager.default.removeItem(at: output)
            let started = ContinuousClock.now
            let disk = try #require(try MachineImportSurveyor.open(name, files).0.reader)
            let writer = try SparseFileWriter(creating: output, stop: nil, limit: .max)
            try disk.copy(into: writer)
            #expect(try Self.sha256(of: output) == String(parts[1]), "\(name)")
            print("VMDK conversion cross-check: \(name) converted in \(ContinuousClock.now - started)")
        }
    }

    @Test(
        .timeLimit(.minutes(10)),
        .enabled(
            if: FileManager.default.fileExists(atPath: ImportCrossCheck.qemuImg.path), "Needs Homebrew's qemu-img."))
    func qemuReadsTheExpandingImageAsWritten() async throws {
        let folder = try #require(Self.folder)
        let text = try String(contentsOf: folder.appending(path: "checksums.txt"), encoding: .utf8)
        let expected = try #require(
            text.split(separator: "\n").first { $0.hasPrefix("sparse.vmdk ") }?.split(separator: " ").last)
        let work = FileManager.default.temporaryDirectory.appending(
            path: "osmates-crosscheck-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let raw = work.appending(path: "disk.raw")
        let (files, handles) = try Self.named(folder)
        defer { for handle in handles { try? handle.close() } }
        let disk = try #require(try MachineImportSurveyor.open("sparse.vmdk", files).0.reader)
        try disk.copy(into: try SparseFileWriter(creating: raw, stop: nil, limit: .max))
        let image = work.appending(path: "disk.hds")
        try ImportFixtures.writeExpandingImage(fromRAW: raw, to: image)
        let back = work.appending(path: "back.raw")
        // qemu-img finds the format by its magic; a disk of gigabytes, within the test's limit.
        let qemu = try await HostTool.run(
            Self.qemuImg.path, ["convert", "-O", "raw", image.path, back.path], within: .seconds(9 * 60))
        #expect(qemu.status == 0)
        #expect(try Self.sha256(of: back) == String(expected))
    }
}
