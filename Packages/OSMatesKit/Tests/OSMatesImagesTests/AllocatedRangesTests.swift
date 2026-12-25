import Darwin
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

// A small file can name a table many times over, and its disk's ranges are then many more than its bytes: they are
// counted in order and never held together (ADR-0117 point 7).
@Suite(.timeLimit(.minutes(1))) struct AllocatedRangesTests {
    static func peak() -> UInt64 {
        var information = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &information) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        precondition(status == 0)
        return information.ri_lifetime_max_phys_footprint
    }

    @Test func aMillionRangesTakeNoMemory() async throws {
        await #expect(processExitsWith: .success) {
            let folder = try ImportTestFolder()
            try folder.write("shared.vmdk", ImportFixtures.sharedTableVMDK(capacity: 8 << 30))
            try folder.write("shared.qcow2", ImportFixtures.sharedTableQCOW2(size: 1 << 30))
            let files = try folder.named()
            for (name, half) in [("shared.vmdk", UInt64(4 << 30)), ("shared.qcow2", 512 << 20)] {
                let disk = try #require(try MachineImportSurveyor.open(name, files).0.reader)
                let before = AllocatedRangesTests.peak()
                let bytes = try disk.allocatedBytes()
                let grown = AllocatedRangesTests.peak() - before
                precondition(bytes == half)
                precondition(grown < 8 << 20)
            }
        }
    }

    // Layers whose ranges touch, overlap, lie inside one another and end past one another.
    @Test func theUnionOfLayersIsInOrderAndMerged() throws {
        let layers: [[Range<UInt64>]] = [
            [10..<20, 40..<50, 90..<100], [0..<5, 20..<25, 45..<60], [], [12..<14, 47..<48, 100..<101],
        ]
        var union: [Range<UInt64>] = []
        try Ranges.union(
            of: layers.count, next: { layer, offset in layers[layer].first { $0.upperBound > offset } },
            body: { union.append($0) })
        #expect(union == [0..<5, 10..<25, 40..<60, 90..<101])
    }

    // A descriptor or a DiskDescriptor.xml may name one file for each extent or layer, and each is read of its own.
    @Test func theTablesOfOneImportAreBoundedTogether() throws {
        let capacity = 64 << 20
        let table = capacity / (4096 * 512) * 4
        let folder = try ImportTestFolder()
        try folder.write("extent.vmdk", ImportFixtures.sharedTableVMDK(capacity: capacity))
        let extents = (0..<4).map { _ in "RW \(capacity / 512) SPARSE \"extent.vmdk\"" }
        try folder.write(
            "disk.vmdk",
            Data(
                ("# Disk DescriptorFile\nversion=1\nCID=12345678\nparentCID=ffffffff\n"
                    + "createType=\"twoGbMaxExtentSparse\"\n" + extents.joined(separator: "\n") + "\n").utf8))
        #expect(try VMDKDisk(top: "disk.vmdk", files: folder.named(largestTables: 4 * table)).size == 256 << 20)
        #expect(throws: ImportProblem.malformed(.grainTable)) {
            try VMDKDisk(top: "disk.vmdk", files: folder.named(largestTables: 4 * table - 1))
        }

        let disk = ImportFixtures.patterned()
        let guids = (1...4).map { "{\($0)1111111-2222-3333-4444-555555555555}" }
        let images = guids.enumerated().map { index, guid in
            ImportFixtures.XMLImage(
                guid: guid, file: "one.hds", parent: index == 0 ? ImportFixtures.noneGUID : guids[index - 1])
        }
        try folder.write(
            "Windows.hdd/DiskDescriptor.xml",
            ImportFixtures.diskDescriptor(sectors: disk.count / 512, images: images, top: guids[3]))
        try folder.write("Windows.hdd/one.hds", ImportFixtures.expandingImage(disk))
        let clusters = disk.count / (128 * 512) * 4
        let descriptor = "Windows.hdd/DiskDescriptor.xml"
        _ = try MachineImportSurveyor.open(descriptor, folder.named(largestTables: 4 * clusters))
        #expect(throws: ImportProblem.malformed(.bat)) {
            _ = try MachineImportSurveyor.open(descriptor, folder.named(largestTables: 4 * clusters - 1))
        }
    }
}
