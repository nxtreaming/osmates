import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesXPC

// A client opens another app's machine as its entries and the descriptors of what the import reads, without following
// a link (ADR-0117).
@Suite struct HandedSourceTests {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-handed-\(UUID().uuidString)/Windows 11", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for name in [
            "Windows 11.vmx", "Windows 11.vmdk", "Windows 11.nvram", "machine.log", "Data/disk.qcow2",
            "Data/deep/too-deep.vmdk", "W.hdd/DiskDescriptor.xml", "W.hdd/W.hdd.0.{x}.hds",
        ] {
            let file = root.appending(path: name)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(name.utf8).write(to: file)
        }
        try FileManager.default.createDirectory(
            at: root.appending(path: "Windows 11.vmx.lck"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: root.appending(path: "linked.vmdk"), withDestinationURL: URL(filePath: "/etc/hosts"))
    }

    @Test func walksAFolderToDepthTwoAndHandsWhatTheImportReads() throws {
        let source = try HandedFiles.openSource(root)
        defer { source.closeAll() }
        #expect(source.chosen == nil && source.folder == root.path(percentEncoded: false))
        #expect(source.entries.contains("Windows 11.vmx.lck") && source.entries.contains("Data/deep"))
        #expect(!source.entries.contains("Data/deep/too-deep.vmdk"))
        #expect(
            source.files.map(\.name).sorted() == [
                "Data/disk.qcow2", "W.hdd/DiskDescriptor.xml", "W.hdd/W.hdd.0.{x}.hds", "Windows 11.vmdk",
                "Windows 11.vmx",
            ])
        #expect(!source.files.contains { $0.name == "linked.vmdk" })
    }

    @Test func aChosenFileComesWithTheFilesBesideIt() throws {
        let source = try HandedFiles.openSource(root.appending(path: "Windows 11.nvram"))
        defer { source.closeAll() }
        #expect(source.chosen == "Windows 11.nvram")
        #expect(
            source.files.map(\.name).contains("Windows 11.nvram")
                && source.files.map(\.name).contains("Windows 11.vmdk"))
        #expect(!source.entries.contains("Data/disk.qcow2"))
    }

    @Test func aLinkIsNotFollowed() throws {
        #expect(throws: (any Error).self) { try HandedFiles.openSource(root.appending(path: "linked.vmdk")) }
    }
}
