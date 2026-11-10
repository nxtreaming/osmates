import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

// Export Disk…: RAW of disk 1 first, a disk picker only for disks an import brought, and the name following the
// format (ADR-0147 point 8).
@Suite struct DiskExportChoiceTests {
    @Test func startsWithRAWOfTheRootDisk() {
        let choice = DiskExportChoice(diskCount: 1)
        #expect(choice.format == .raw && choice.disk == 1 && choice.disks == 1...1)
        #expect(choice.suggestedName(for: "dev") == "dev.img")
        #expect(DiskExportChoice(diskCount: 3).disks == 1...3)
        #expect(DiskExportChoice(diskCount: 0).disks == 1...1)
        #expect(DiskExportChoice(diskCount: 99).disks == DiskExportRequest.disks)
    }

    @Test func theNameFollowsTheFormat() {
        var choice = DiskExportChoice(diskCount: 1)
        choice.format = .qcow2
        #expect(choice.renamed("dev.img") == "dev.qcow2")
        #expect(choice.renamed("dev.QCOW2") == "dev.QCOW2", "the extension it has already")
        #expect(choice.renamed("backup") == "backup.qcow2")
        #expect(choice.renamed("notes.v2") == "notes.v2.qcow2")
        choice.format = .raw
        #expect(choice.renamed("dev.qcow2") == "dev.img")
    }
}
