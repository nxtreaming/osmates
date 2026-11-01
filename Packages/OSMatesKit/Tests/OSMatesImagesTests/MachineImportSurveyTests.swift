import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

// Another app's machine folders around synthetic Windows 11 disks (ADR-0117).
@Suite(.timeLimit(.minutes(1))) struct MachineImportSurveyTests {
    static let windows = SyntheticDisk.windowsDisk()
    static let plainWindows = SyntheticDisk.windowsDisk(bitLocker: false)

    func vmdk(_ disk: Data = windows, name: String, _ options: ImportFixtures.SparseOptions = .init()) -> Data {
        ImportFixtures.sparseVMDK(disk, name: name, options)
    }

    @Test func readsAVMXFolder() throws {
        let folder = try ImportTestFolder()
        try folder.write("Windows 11.vmx", ImportFixtures.vmx())
        try folder.write("Windows 11.vmdk", vmdk(name: "Windows 11.vmdk"))
        try folder.write("Windows 11.nvram", Data(count: 512))
        let found = try folder.survey()
        let survey = found.survey
        #expect(survey.layout == .vmx && survey.disk.file == "Windows 11.vmdk" && survey.disk.format == .vmdkSparse)
        #expect(survey.systemUUID?.uuidString == "B6D43842-9000-753E-9406-B310EAFA2B1E" && survey.uuidOrigin == .vmx)
        #expect(survey.cpuCount == 4 && survey.memorySize == 6 << 30 && survey.suggestedName == "windows-11")
        #expect(survey.disk.controller == .nvme && survey.disk.sparseOnly && survey.bitLocker)
        #expect(survey.boot.partition == 1 && survey.boot.hasRemovableLoader && survey.boot.bitLockerPartitions == [3])
        #expect(survey.leftBehind.contains(.tpm(known: true)) && survey.leftBehind.contains(.guestTools))
        #expect(try found.disk.contents() == Self.windows)
    }

    @Test func readsAPlistBundle() throws {
        let folder = try ImportTestFolder()
        try folder.write("config.plist", ImportFixtures.machinePlist(drives: [.init("disk.img")]))
        try folder.write("Data/efi_vars.fd", Data(count: 4096))
        try folder.write("Data/disk.img", Self.windows)
        let survey = try folder.survey().survey
        #expect(survey.layout == .machinePlist && survey.disk.file == "Data/disk.img" && survey.disk.format == .raw)
        #expect(survey.uuidOrigin == .settingsPlist && survey.systemUUID != nil && survey.suggestedName == "windows")
    }

    @Test func readsAnHDDFolder() throws {
        let folder = try ImportTestFolder()
        try folder.write(
            "Windows.hdd/DiskDescriptor.xml",
            ImportFixtures.diskDescriptor(
                sectors: Self.windows.count / 512,
                images: [ImportFixtures.XMLImage(guid: ImportFixtures.topGUID, file: "disk.hds")]))
        try folder.write("Windows.hdd/disk.hds", ImportFixtures.expandingImage(Self.windows))
        let survey = try folder.survey().survey
        #expect(survey.layout == .hddFolder && survey.disk.format == .hddExpanding && survey.systemUUID == nil)
        #expect(survey.disk.file == "Windows.hdd/DiskDescriptor.xml")
    }

    @Test func aChosenDiskIsImportedAndUnrelatedDisksStayOut() throws {
        let folder = try ImportTestFolder()
        try folder.write("a.vmdk", vmdk(name: "a.vmdk"))
        try folder.write("b.vmdk", vmdk(name: "b.vmdk"))
        #expect(try folder.refusal() == .severalWindowsDisks)
        let survey = try folder.survey(chosen: "b.vmdk").survey
        #expect(survey.disk.file == "b.vmdk" && survey.layout == .disk)
        #expect(!survey.leftBehind.contains { if case .otherDisks = $0 { true } else { false } })
    }

    @Test func aChosenDeltaOverridesTheVMXsDiskAndKeepsItsUUID() throws {
        let folder = try ImportTestFolder()
        try folder.write("Windows 11.vmx", ImportFixtures.vmx())
        try folder.write("Windows 11.vmdk", vmdk(name: "Windows 11.vmdk"))
        var child = ImportFixtures.SparseOptions()
        child.cid = 0x2222_2222
        child.parentCID = 0x1234_5678
        child.parentHint = "Windows 11.vmdk"
        child.grains = []
        try folder.write("Windows 11-000001.vmdk", vmdk(name: "Windows 11-000001.vmdk", child))
        let survey = try folder.survey(chosen: "Windows 11-000001.vmdk").survey
        #expect(survey.disk.file == "Windows 11-000001.vmdk" && survey.disk.snapshotsBelow == 1)
        #expect(survey.systemUUID?.uuidString == "B6D43842-9000-753E-9406-B310EAFA2B1E")
    }

    @Test func aPartlyEncryptedVMXFindsItsDisksInTheFolder() throws {
        let folder = try ImportTestFolder()
        try folder.write("Windows 11.vmx", ImportFixtures.vmx(encrypted: true))
        try folder.write("Windows 11.vmdk", vmdk(name: "Windows 11.vmdk"))
        let survey = try folder.survey().survey
        #expect(survey.settingsEncrypted && survey.systemUUID == nil && survey.disk.file == "Windows 11.vmdk")
        #expect(survey.identityLine.contains("partly encrypted"))
    }

    @Test func encryptionLinesOverPlainDataAreReadAndOverRandomDataRefused() throws {
        var options = ImportFixtures.SparseOptions()
        options.encryptionLines = true
        let plain = try ImportTestFolder()
        try plain.write("disk.vmdk", vmdk(name: "disk.vmdk", options))
        #expect(try plain.survey(chosen: "disk.vmdk").survey.disk.file == "disk.vmdk")
        var random = Data(count: Self.windows.count)
        var state: UInt64 = 7
        for index in 0..<random.count {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            random[index] = UInt8(truncatingIfNeeded: state >> 33)
        }
        let encrypted = try ImportTestFolder()
        try encrypted.write("disk.vmdk", vmdk(random, name: "disk.vmdk", options))
        #expect(try encrypted.refusal(chosen: "disk.vmdk") == .encrypted)
    }

    @Test func lockFoldersAndSuspendStatesAreRefused() throws {
        let open = try ImportTestFolder()
        try open.write("Windows 11.vmx", ImportFixtures.vmx())
        try open.write("Windows 11.vmdk", vmdk(name: "Windows 11.vmdk"))
        try open.folder("Windows 11.vmx.lck")
        #expect(try open.refusal() == .stillOpen(file: "Windows 11.vmx.lck"))
        let suspended = try ImportTestFolder()
        try suspended.write("Windows 11.vmx", ImportFixtures.vmx(checkpoint: "Windows 11-1.vmss"))
        try suspended.write("Windows 11.vmdk", vmdk(name: "Windows 11.vmdk"))
        try suspended.write("Windows 11-1.vmss", Data(count: 512))
        #expect(try suspended.refusal() == .suspended)
    }

    // A snapshot whose entry holds a machine's state is kept as qcow2 keeps it, and stays behind with its count.
    @Test func aQCOW2SavedStateIsCountedNotRefused() throws {
        var file = SyntheticImages.qcow2(Self.windows)
        let table = file.count
        var entry = Data(count: 48)
        entry[13] = 1
        entry[15] = 5
        entry.replaceSubrange(32..<36, with: [0, 0x10, 0, 0])
        entry.replaceSubrange(40..<46, with: Data("1saved".utf8))
        file.append(entry + Data(count: (1 << 16) - entry.count))
        file.replaceSubrange(60..<64, with: [0, 0, 0, 1])
        file.replaceSubrange(64..<72, with: withUnsafeBytes(of: UInt64(table).bigEndian, Array.init))
        let folder = try ImportTestFolder()
        try folder.write("disk.qcow2", file)

        let survey = try folder.survey().survey
        #expect(survey.disk.format == .qcow2 && survey.disk.file == "disk.qcow2")
        #expect(survey.savedStates == 1 && survey.disk.snapshotsBelow == 1)
        #expect(survey.leftBehind.contains(.savedStates(1)) && survey.leftBehind.contains(.snapshots(1)))
    }

    // Monolithic sparse files name their parents in the descriptors they embed: the chain's top is the current state,
    // which a VMX whose device keys are encrypted does not name, and sorted names would not find.
    func sparseChain(_ folder: ImportTestFolder, deltas: [String], branching: Bool = false) throws {
        try folder.write("Windows 11.vmdk", vmdk(name: "Windows 11.vmdk"))
        var parent = (name: "Windows 11.vmdk", cid: UInt32(0x1234_5678))
        for (index, name) in deltas.enumerated() {
            var child = ImportFixtures.SparseOptions()
            child.cid = 0x2222_2222 + UInt32(index)
            child.parentCID = parent.cid
            child.parentHint = parent.name
            child.grains = [0]
            try folder.write(name, vmdk(name: name, child))
            if !branching { parent = (name, child.cid) }
        }
    }

    @Test func aPartlyEncryptedVMXImportsTheTopOfASparseChain() throws {
        let folder = try ImportTestFolder()
        try folder.write("Windows 11.vmx", ImportFixtures.vmx(encrypted: true))
        try sparseChain(folder, deltas: ["Windows 11-000001.vmdk", "Windows 11-000002.vmdk", "Windows 11-000003.vmdk"])
        let survey = try folder.survey().survey
        #expect(survey.disk.file == "Windows 11-000003.vmdk" && survey.disk.snapshotsBelow == 3)
    }

    @Test func aFolderWithoutSettingsImportsTheTopOfASparseChain() throws {
        let folder = try ImportTestFolder()
        try sparseChain(folder, deltas: ["Windows 11-000001.vmdk", "Windows 11-000002.vmdk", "Windows 11-000003.vmdk"])
        let survey = try folder.survey().survey
        #expect(survey.layout == .disk && survey.disk.file == "Windows 11-000003.vmdk")
    }

    @Test func twoSparseDeltasOverOneBaseBranch() throws {
        let branched = try ImportTestFolder()
        try sparseChain(branched, deltas: ["Windows 11-000001.vmdk", "Windows 11-000002.vmdk"], branching: true)
        #expect(try branched.refusal() == .branchingSnapshots)
        try branched.write("Windows 11.vmx", ImportFixtures.vmx(encrypted: true))
        #expect(try branched.refusal() == .branchingSnapshots)
    }

    @Test func severalMachinesAndSeveralWindowsDisksAreRefused() throws {
        let machines = try ImportTestFolder()
        try machines.write("a.vmx", ImportFixtures.vmx())
        try machines.write("b.vmx", ImportFixtures.vmx())
        #expect(try machines.refusal() == .severalMachines)
    }

    @Test func x64WindowsAndLinuxAreRefusedWithWhatTheyAre() throws {
        let x64 = try ImportTestFolder()
        try x64.write("disk.vmdk", vmdk(SyntheticDisk.windowsDisk(machine: 0x8664), name: "disk.vmdk"))
        #expect(try x64.refusal() == .x64Windows)
        let esp = SyntheticDisk.fat(
            sectors: 2048, kind: .fat12, files: [SyntheticDisk.arm64Loader], sectorsPerCluster: 1
        ).bytes
        let linux = SyntheticDisk.gpt(
            size: 2 << 20, partitions: [SyntheticDisk.Partition(type: PartitionType.efiSystem, start: 64, volume: esp)])
        let fromVMDK = try ImportTestFolder()
        try fromVMDK.write("debian.vmdk", vmdk(linux, name: "debian.vmdk"))
        #expect(try fromVMDK.refusal() == .notWindows(.convertThenLinux, file: "debian.vmdk"))
        let fromRAW = try ImportTestFolder()
        try fromRAW.write("debian.img", linux)
        #expect(try fromRAW.refusal() == .notWindows(.linux, file: "debian.img"))
    }

    @Test func bitLockerComesFromItsSectorOnly() throws {
        let folder = try ImportTestFolder()
        try folder.write("disk.img", Self.plainWindows)
        let survey = try folder.survey().survey
        #expect(!survey.bitLocker && survey.disk.format == .raw && !survey.disk.sparseOnly)
    }

    @Test func listsWhatStaysBehind() throws {
        let folder = try ImportTestFolder()
        try folder.write(
            "Windows 11.vmx",
            ImportFixtures.vmx(disks: [.init("nvme0:0", "Windows 11.vmdk"), .init("nvme0:1", "data.vmdk")]))
        try folder.write("Windows 11.vmdk", vmdk(name: "Windows 11.vmdk"))
        try folder.write("data.vmdk", vmdk(Data(count: 1 << 20), name: "data.vmdk"))
        try folder.write("Windows 11-Snapshot1.vmsn", Data(count: 512))
        let survey = try folder.survey().survey
        #expect(survey.leftBehind.contains(.otherDisks(["data.vmdk"])))
        #expect(survey.leftBehind.contains(.savedStates(1)) && survey.savedStates == 1)
        #expect(survey.leftBehindLines.contains { $0.contains("BitLocker") })
    }

    @Test func theEstimateIsWhatTheSourceHolds() throws {
        let sparse = try ImportTestFolder()
        try sparse.write("disk.vmdk", vmdk(name: "disk.vmdk"))
        let survey = try sparse.survey().survey
        #expect(survey.disk.sparseOnly && survey.disk.estimate > 0 && survey.disk.estimate < survey.disk.virtualSize)
        let flat = try ImportTestFolder()
        let (descriptor, data) = ImportFixtures.flatVMDK(Self.windows, name: "disk.vmdk", flatName: "disk-flat.vmdk")
        try flat.write("disk.vmdk", descriptor)
        try flat.write("disk-flat.vmdk", data)
        #expect(try !flat.survey(chosen: "disk.vmdk").survey.disk.sparseOnly)
    }
}
