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

    // A VM.bundle's platform files and ASIF disks too; a save file and a layer are entries only (ADR-0147 points 4
    // and 6).
    @Test func handsAVMBundlesFilesAndASIFDisks() throws {
        let bundle = root.deletingLastPathComponent().appending(path: "VM.bundle", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        for name in ["HardwareModel", "MachineIdentifier", "AuxiliaryStorage", "Disk.img", "SaveFile.vzvmsave"] {
            try Data(name.utf8).write(to: bundle.appending(path: name))
        }
        try FileManager.default.createDirectory(
            at: bundle.appending(path: "Data", directoryHint: .isDirectory), withIntermediateDirectories: true)
        try Data("shdw".utf8).write(to: bundle.appending(path: "Data/disk.asif"))
        let source = try HandedFiles.openSource(bundle)
        defer { source.closeAll() }
        #expect(
            source.files.map(\.name).sorted() == [
                "AuxiliaryStorage", "Data/disk.asif", "Disk.img", "HardwareModel", "MachineIdentifier",
            ])
        #expect(source.entries.contains("SaveFile.vzvmsave"))
    }

    // Below depth 2 the walk lists saved states alone, to depth 4, and hands nothing (ADR-0147 point 6).
    @Test func listsSavedStatesFoldersDown() throws {
        for name in [
            "Data/deep/State.vzvmsave", "States/One/Saved/State.vzvmsave", "States/One/Saved/Windows-1.VMSS",
            "States/One/Saved/disk.vmdk", "States/One/Saved/Five/State.vzvmsave",
        ] {
            let file = root.appending(path: name)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(name.utf8).write(to: file)
        }
        let source = try HandedFiles.openSource(root)
        defer { source.closeAll() }
        #expect(source.entries.contains("Data/deep/State.vzvmsave"))
        #expect(source.entries.contains("States/One/Saved/State.vzvmsave"))
        #expect(source.entries.contains("States/One/Saved/Windows-1.VMSS"))
        #expect(!source.entries.contains("States/One/Saved/Five/State.vzvmsave"))
        #expect(!source.entries.contains("States/One/Saved/disk.vmdk") && !source.entries.contains("States/One/Saved"))
        #expect(!source.files.contains { $0.name.hasPrefix("States/") || $0.name.hasPrefix("Data/deep/") })
        let chosen = try HandedFiles.openSource(root.appending(path: "Windows 11.vmx"))
        defer { chosen.closeAll() }
        #expect(!chosen.entries.contains { ImportSurvey.isSavedState($0) })
    }

    // A folder chosen by mistake isn't read whole: past 4,096 names below depth 2 the walk goes no further down.
    @Test func stopsGoingDownAfterItsBound() throws {
        let crowded = root.appending(path: "Many/A", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: crowded, withIntermediateDirectories: true)
        for index in 0...ImportProblem.maximumEntries {
            try Data().write(to: crowded.appending(path: "\(index)"))
        }
        for name in ["Many/0/State.vzvmsave", "Many/B/State.vzvmsave"] {
            let file = root.appending(path: name)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(name.utf8).write(to: file)
        }
        let source = try HandedFiles.openSource(root)
        defer { source.closeAll() }
        #expect(source.entries.contains("Many/0/State.vzvmsave") && source.entries.contains("Many/B"))
        #expect(!source.entries.contains("Many/B/State.vzvmsave"))
    }

    @Test func aLinkIsNotFollowed() throws {
        #expect(throws: (any Error).self) { try HandedFiles.openSource(root.appending(path: "linked.vmdk")) }
    }
}
