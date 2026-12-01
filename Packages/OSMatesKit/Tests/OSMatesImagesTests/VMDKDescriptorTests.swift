import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

@Suite struct VMDKDescriptorTests {
    func descriptor(_ lines: [String]) throws(ImportProblem) -> VMDKDescriptor {
        try VMDKDescriptor(Data(lines.joined(separator: "\n").utf8))
    }

    @Test func readsEveryHostedTypeAndExtent() throws {
        let types = [
            "monolithicSparse", "monolithicFlat", "twoGbMaxExtentSparse", "twoGbMaxExtentFlat", "streamOptimized",
            "vmfs",
        ]
        for type in types {
            let read = try descriptor([
                "# Disk DescriptorFile", "version=1", "CID=fffffffe", "parentCID=ffffffff", "createType=\"\(type)\"",
                "RW 2048 SPARSE \"a.vmdk\"", "RW 1024 FLAT \"b-flat.vmdk\" 4", "RDONLY 512 VMFS \"c.vmdk\"",
                "RW 512 ZERO",
            ])
            #expect(read.extents.map(\.sectors) == [2048, 1024, 512, 512])
            #expect(read.extents.map(\.type) == [.sparse, .flat, .vmfs, .zero])
            #expect(read.extents[1].offset == 4 && read.extents[1].file == "b-flat.vmdk")
            #expect(read.parentCID == VMDKDescriptor.noParent && read.cid == 0xFFFF_FFFE)
        }
    }

    @Test func takesQuotedAndUnquotedValuesAndCRLF() throws {
        let read = try VMDKDescriptor(
            Data(
                "version=1\r\nCID = 12ab\r\nparentCID=ffffffff\r\ncreateType = monolithicSparse\r\nRW 8 SPARSE \"x.vmdk\"\r\n"
                    .utf8))
        #expect(read.cid == 0x12AB && read.createType == "monolithicSparse" && read.extents.count == 1)
    }

    @Test func takesNoSignInAnIDOrANumber() throws {
        let type = "createType=\"monolithicFlat\""
        for lines in [
            ["parentCID=+ffffffff", "RW 8 FLAT \"x\" 0"], ["parentCID=-0", "RW 8 FLAT \"x\" 0"], ["RW +8 FLAT \"x\" 0"],
            ["RW 8 FLAT \"x\" +4"], ["RW 8 FLAT \"x\" -0"],
        ] {
            #expect(throws: ImportProblem.malformed(.vmdkDescriptor), "\(lines)") { try descriptor([type] + lines) }
        }
        #expect(try descriptor([type, "CID=000000012ab", "RW 8 FLAT \"x\" 0"]).cid == 0x12AB)
        for cid in ["+fffffffe", "-0"] {
            #expect(try descriptor([type, "CID=\(cid)", "RW 8 FLAT \"x\" 0"]).cid == nil, "\(cid)")
        }
    }

    @Test func notesEncryptionLines() throws {
        let read = try descriptor([
            "createType=\"monolithicSparse\"", "RW 8 SPARSE \"x.vmdk\"", "encryption.keySafe = \"key/list\"",
            "ddb.uuid = \"60 00 C2 9b\"",
        ])
        #expect(read.encrypted)
    }

    @Test func refusesWhatOSMatesDoesNotRead() throws {
        let cases: [(String, String, ImportProblem)] = [
            ("seSparse", "RW 8 SPARSE \"x.vmdk\"", .unsupported(.seSparse)),
            ("vmfsSparse", "RW 8 SPARSE \"x.vmdk\"", .unsupported(.vmfsSparse)),
            ("vmfsRawDeviceMap", "RW 8 VMFSRDM \"x.vmdk\"", .unsupported(.rawDeviceMap)),
            ("monolithicSparse", "NOACCESS 8 SPARSE \"x.vmdk\"", .unsupported(.noAccessExtent)),
            ("monolithicSparse", "RW 8 SESPARSE \"x.vmdk\"", .unsupported(.seSparse)),
            ("partitionedDevice", "RW 8 FLAT \"x.vmdk\" 0", .unsupported(.customDevice)),
        ]
        for (type, extent, problem) in cases {
            #expect(throws: problem) { try descriptor(["createType=\"\(type)\"", extent]) }
        }
    }

    @Test func refusesExtentsOverTheBounds() throws {
        #expect(throws: ImportProblem.malformed(.vmdkDescriptor)) {
            try descriptor(["createType=\"monolithicSparse\"", "RW 4294967297 SPARSE \"x.vmdk\""])
        }
        #expect(throws: ImportProblem.tooLarge(4096 << 30)) {
            try descriptor([
                "createType=\"monolithicFlat\"", "RW 4294967296 FLAT \"a\" 0", "RW 4294967296 FLAT \"b\" 0",
            ])
        }
        let big = Data(count: 65 << 10)
        #expect(throws: ImportProblem.malformed(.vmdkDescriptor)) { try VMDKDescriptor(big) }
        let longLine = "ddb.comment = \"" + String(repeating: "a", count: 5 << 10) + "\""
        #expect(throws: ImportProblem.malformed(.vmdkDescriptor)) {
            try descriptor(["createType=\"monolithicSparse\"", "RW 8 SPARSE \"x.vmdk\"", longLine])
        }
        let extents = (0...1024).map { _ in "RW 8 ZERO" }
        #expect(throws: ImportProblem.malformed(.vmdkDescriptor)) {
            try descriptor(["createType=\"monolithicSparse\""] + extents)
        }
    }
}

@Suite struct VMXFileTests {
    @Test func readsMicrosoftsPairAndTheKnowledgeBasesBytes() throws {
        let vmx = try VMXFile(ImportFixtures.vmx())
        #expect(vmx.systemUUID?.uuidString == "B6D43842-9000-753E-9406-B310EAFA2B1E")
        let other = try VMXFile(
            ImportFixtures.vmx(uuidBIOS: "00 11 22 33 44 55 66 77-88 99 aa bb cc dd ee ff"))
        #expect(other.systemUUID?.uuidString == "33221100-5544-7766-8899-AABBCCDDEEFF")
    }

    @Test func readsKeysInAnyCaseAndDecodesBars() throws {
        let vmx = try VMXFile(Data("DisplayName = \"Win|22dows\"\nNUMVCPUS = \"6\"\nMemSize = \"8192\"\n".utf8))
        #expect(vmx.displayName == "Win\"dows" && vmx.cpuCount == 6 && vmx.memorySize == 8 << 30)
    }

    @Test func readsDisksInBusOrderAndSkipsDiscs() throws {
        let vmx = try VMXFile(
            ImportFixtures.vmx(disks: [
                .init("sata0:1", "data.vmdk"), .init("nvme0:0", "boot.vmdk"),
                .init("sata0:0", "install.iso", deviceType: "cdrom-image"),
                .init("scsi0:0", "old.vmdk", present: false),
                .init("scsi0:1", "scsi.vmdk", deviceType: "scsi-hardDisk"),
            ]))
        #expect(vmx.disks.map(\.file) == ["boot.vmdk", "data.vmdk", "scsi.vmdk"])
        #expect(vmx.disks.map(\.controller) == [.nvme, .sata, .scsi])
    }

    // ADR-0147 point 2: a static address before a generated one, and none that is multicast.
    @Test func readsEthernetAddresses() throws {
        let both = try VMXFile(
            ImportFixtures.vmx(macAddress: "00:50:56:00:00:01", generatedMACAddress: "00:0c:29:3e:4f:51"))
        #expect(both.macAddress == MACAddress("00:50:56:00:00:01"))
        let generated = try VMXFile(ImportFixtures.vmx(generatedMACAddress: "00:0c:29:3e:4f:51"))
        #expect(generated.macAddress == MACAddress("00:0c:29:3e:4f:51"))
        let multicast = try VMXFile(ImportFixtures.vmx(macAddress: "01:00:5e:00:00:01"))
        #expect(multicast.macAddress == nil)
        #expect(try VMXFile(ImportFixtures.vmx()).macAddress == nil)
    }

    @Test func readsTheCheckpoint() throws {
        let vmx = try VMXFile(ImportFixtures.vmx(checkpoint: "Windows 11-1.vmss"))
        #expect(vmx.checkpointState == "Windows 11-1.vmss")
    }

    @Test func aPartlyEncryptedFileGivesItsPlaintextKeysOnly() throws {
        let vmx = try VMXFile(ImportFixtures.vmx(encrypted: true))
        #expect(vmx.isEncrypted && vmx.hasTPM)
        #expect(vmx.displayName == "Windows 11" && vmx.systemUUID == nil && !vmx.namesDevices && vmx.disks.isEmpty)
    }

    @Test func refusesABadUUIDAndTakesNoneForZeros() throws {
        #expect(throws: ImportProblem.malformed(.vmxFile)) {
            try VMXFile(ImportFixtures.vmx(uuidBIOS: "42 38 d4 b6 00 90 3e 75-94 06 b3 10 ea fa 2b"))
        }
        let zeros = try VMXFile(ImportFixtures.vmx(uuidBIOS: "00 00 00 00 00 00 00 00-00 00 00 00 00 00 00 00"))
        #expect(zeros.systemUUID == nil)
    }

    @Test func takesNoSignInANumberAnEscapeOrADevice() throws {
        for uuid in [
            "+2 38 d4 b6 00 90 3e 75-94 06 b3 10 ea fa 2b 1e", "42 38 d4 b6 00 90 3e 75-94 06 b3 10 ea fa 2b -0",
        ] {
            #expect(throws: ImportProblem.malformed(.vmxFile)) { try VMXFile(ImportFixtures.vmx(uuidBIOS: uuid)) }
        }
        let vmx = try VMXFile(Data("displayName = \"A|+2B|-0\"\nnumvcpus = \"+6\"\nmemsize = \"+8192\"\n".utf8))
        #expect(vmx.displayName == "A|+2B|-0" && vmx.cpuCount == nil && vmx.memorySize == nil)
        let signed = try VMXFile(
            ImportFixtures.vmx(disks: [
                .init("nvme0:0", "boot.vmdk"), .init("sata+0:1", "bus.vmdk"), .init("sata0:-0", "unit.vmdk"),
            ]))
        #expect(signed.disks.map(\.file) == ["boot.vmdk"])
        let address = try VMXFile(ImportFixtures.vmx(macAddress: "+0:50:56:00:00:01"))
        #expect(address.macAddress == nil)
    }
}

@Suite struct MachinePlistTests {
    @Test(arguments: [false, true]) func readsTheKeysInXMLAndBinary(_ binary: Bool) throws {
        let plist = try #require(try MachinePlist(ImportFixtures.machinePlist(binary: binary)))
        #expect(plist.name == "Windows")
        #expect(plist.systemUUID?.uuidString == "B6D43842-9000-753E-9406-B310EAFA2B1E" && !plist.uuidOverridden)
        #expect(plist.cpuCount == 4 && plist.memorySize == 6 << 30 && plist.hasTPM)
        #expect(plist.drives == [MachinePlist.Drive(imageName: "disk.qcow2", isDisk: true, controller: .nvme)])
    }

    @Test func extraArgumentsWithAUUIDMakeItUnknown() throws {
        for arguments in [
            ["-uuid", "AAAAAAAA-0000-0000-0000-000000000001"], ["-smbios", "type=1,uuid=1234"],
            ["-smbios type=1,uuid=1234"],
        ] {
            let plist = try #require(try MachinePlist(ImportFixtures.machinePlist(arguments: arguments)))
            #expect(plist.uuidOverridden, "\(arguments)")
        }
        let plist = try #require(try MachinePlist(ImportFixtures.machinePlist(arguments: ["-smbios", "type=0"])))
        #expect(!plist.uuidOverridden)
    }

    @Test func aValueOfTheWrongTypeIsAbsent() throws {
        let plist: [String: Any] = [
            "Backend": "QEMU", "Information": ["UUID": 12, "Name": ["x"]], "System": ["CPUCount": "4"],
            "Drive": [["ImageName": "disk.img", "ImageType": "Disk"]],
        ]
        let read = try #require(
            try MachinePlist(PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)))
        #expect(read.systemUUID == nil && read.name == nil && read.cpuCount == nil && read.memorySize == nil)
        #expect(read.drives.first?.controller == nil)
    }

    @Test func refusesMoreThanAMebibyte() throws {
        #expect(throws: ImportProblem.malformed(.settingsPlist)) { try MachinePlist(Data(count: (1 << 20) + 1)) }
    }

    // ADR-0147 point 4: a Backend of Apple says its boot system and, for macOS, its platform's data and auxiliary
    // storage under Data/.
    @Test func readsAnAppleBackendForMacOSAndLinux() throws {
        let mac = try #require(try MachinePlist(ImportFixtures.applePlist(name: "Sonoma")))
        #expect(mac.isApple && mac.operatingSystem == .macOS && !mac.bootsKernel)
        #expect(mac.hardwareModel == Data("model".utf8) && mac.machineIdentifier == Data("identifier".utf8))
        #expect(mac.auxiliaryStorage == "Data/AuxiliaryStorage" && mac.name == "Sonoma")
        #expect(mac.cpuCount == 4 && mac.memorySize == 8 << 30 && mac.systemUUID == nil)
        let linux = try #require(try MachinePlist(ImportFixtures.applePlist(system: "Linux")))
        #expect(linux.operatingSystem == .linux && linux.hardwareModel == nil && linux.auxiliaryStorage == nil)
        let kernel = try #require(try MachinePlist(ImportFixtures.applePlist(system: "Linux", kernel: "Data/Image")))
        #expect(kernel.bootsKernel)
        let qemu = try #require(try MachinePlist(ImportFixtures.machinePlist()))
        #expect(!qemu.isApple && qemu.operatingSystem == nil)
    }

    @Test func readsNvmeReadOnlyAndMacAddress() throws {
        let plist = try #require(
            try MachinePlist(
                ImportFixtures.applePlist(
                    system: "Linux",
                    drives: [.init("disk.img", nvme: true), .init("installer.iso", readOnly: true), .init(nil)],
                    macAddress: "52:54:00:12:34:56")))
        #expect(
            plist.drives == [
                MachinePlist.Drive(imageName: "disk.img", isDisk: true, controller: .nvme),
                MachinePlist.Drive(imageName: "installer.iso", isDisk: false, controller: .virtio),
                MachinePlist.Drive(imageName: nil, isDisk: false, controller: .virtio),
            ])
        #expect(plist.macAddress == MACAddress("52:54:00:12:34:56"))
        let qemu = try #require(try MachinePlist(ImportFixtures.machinePlist(macAddress: "52:54:00:aa:bb:cc")))
        #expect(qemu.macAddress == MACAddress("52:54:00:aa:bb:cc"))
    }

    @Test func refusesAnAuxiliaryStoragePathThatLeavesData() throws {
        for path in ["../AuxiliaryStorage", "Sub/AuxiliaryStorage", "..", ""] {
            #expect(throws: ImportProblem.malformed(.settingsPlist), "\(path)") {
                try MachinePlist(ImportFixtures.applePlist(auxiliaryStorage: path))
            }
        }
    }
}
