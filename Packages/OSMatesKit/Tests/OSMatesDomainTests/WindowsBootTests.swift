import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// The boot check of an imported disk: Windows Boot Manager under long names, its partition, the fallback loader and
// BitLocker volumes (ADR-0117). Linux's check stays as EFIBootCheckTests has it.
@Suite(.timeLimit(.minutes(1))) struct WindowsBootTests {
    func boot(_ disk: Data) throws(DiskImageProblem) -> WindowsBoot {
        try EFIBootCheck.windowsBoot(size: UInt64(disk.count)) { offset, count in
            disk.subdata(in: Int(offset)..<Int(offset) + count)
        }
    }

    @Test func findsTheBootManagerUnderALongMicrosoft() throws {
        let found = try boot(SyntheticDisk.windowsDisk())
        #expect(found.machine == 0xAA64 && found.partition == 1 && found.firstLBA == 64 && found.sectors == 2048)
        #expect(found.partitionGUID == SyntheticDisk.fixedUUID(1) && found.hasRemovableLoader)
        #expect(found.bitLockerPartitions == [3])
    }

    @Test func theRemovableLoaderAloneIsNotWindows() throws {
        #expect(throws: DiskImageProblem.notWindows) {
            try boot(
                SyntheticDisk.gpt(
                    size: 4 << 20,
                    partitions: [
                        SyntheticDisk.Partition(
                            type: PartitionType.efiSystem, start: 64,
                            volume: SyntheticDisk.fat(
                                sectors: 2048, kind: .fat12, files: [SyntheticDisk.arm64Loader], sectorsPerCluster: 1,
                                longNames: true
                            ).bytes)
                    ]))
        }
        #expect(try !boot(SyntheticDisk.windowsDisk(removable: false)).hasRemovableLoader)
    }

    @Test func namesTheMachineOfAnotherBootManager() throws {
        #expect(throws: DiskImageProblem.windowsForMachine(0x8664)) {
            try boot(SyntheticDisk.windowsDisk(machine: 0x8664))
        }
    }

    // Only the long name says Microsoft: its short name is MICROS~1.
    @Test func aBadChecksumLeavesTheShortName() throws {
        var disk = SyntheticDisk.windowsDisk()
        let espStart = 64 * 512
        let volume = disk.subdata(in: espStart..<espStart + 2048 * 512)
        let short = Data("MICROS~1   ".utf8)
        let at = try #require(volume.range(of: short)).lowerBound
        // The long-name entry before the short entry carries its checksum at byte 13.
        disk[espStart + at - 32 + 13] ^= 0xFF
        #expect(throws: DiskImageProblem.notWindows) { try boot(disk) }
    }

    @Test func readsALongNameAcrossTwoClusters() throws {
        // Thirteen files fill the EFI folder's first 512-byte cluster to its last entry, so Microsoft's long-name
        // entry ends it and its short entry starts the next.
        let fillers = (0..<13).map { SyntheticDisk.File("EFI/F\($0).TXT", Data([1])) }
        let esp = SyntheticDisk.fat(
            sectors: 2048, kind: .fat12,
            files: fillers + [
                SyntheticDisk.File("EFI/Microsoft/Boot/bootmgfw.efi", SyntheticDisk.program(machine: 0xAA64))
            ],
            sectorsPerCluster: 1, longNames: true
        ).bytes
        let disk = SyntheticDisk.gpt(
            size: 4 << 20,
            partitions: [SyntheticDisk.Partition(type: PartitionType.efiSystem, start: 64, volume: esp)])
        #expect(try boot(disk).machine == 0xAA64)
    }

    @Test func refusesABadHeaderChecksum() throws {
        var disk = SyntheticDisk.windowsDisk()
        disk[512 + 16] ^= 0xFF
        #expect(throws: DiskImageProblem.damagedPrimaryGPT("its header's checksum does not match")) {
            try boot(disk)
        }
    }

    @Test func linuxsCheckStillFindsTheRemovableLoaderOnAWindowsDisk() throws {
        let disk = SyntheticDisk.windowsDisk()
        let found = try EFIBootCheck.check(size: UInt64(disk.count)) { offset, count in
            disk.subdata(in: Int(offset)..<Int(offset) + count)
        }
        #expect(found.description.contains("BOOTAA64.EFI"))
    }
}

// HD and File device path nodes by UEFI 2.10 section 10.3.5, and Boot0000 first in BootOrder (ADR-0117).
@Suite struct UEFIBootOptionTests {
    static let boot = WindowsBoot(
        machine: 0xAA64, partition: 1, firstLBA: 2048, sectors: 204_800,
        partitionGUID: UUID(uuidString: "7A8C2D11-4E52-4B9C-9D6A-6B1C0E2F3A41")!, hasRemovableLoader: true,
        bitLockerPartitions: [])

    @Test func encodesTheHardDriveAndFileNodes() {
        let option = UEFIBootOption.windowsBootManager(Self.boot)
        let hd = UEFIDevicePathNode.hardDrive(
            partition: 1, start: 2048, size: 204_800, signature: Self.boot.partitionGUID
        ).encoded
        #expect(hd.count == 42 && Array(hd.prefix(4)) == [0x04, 0x01, 42, 0])
        #expect(Array(hd[4..<8]) == [1, 0, 0, 0] && Array(hd[8..<16]) == [0, 8, 0, 0, 0, 0, 0, 0])
        #expect(Array(hd[16..<24]) == [0, 0x20, 3, 0, 0, 0, 0, 0])
        #expect(
            Array(hd[24..<40]) == [0x11, 0x2D, 0x8C, 0x7A, 0x52, 0x4E, 0x9C, 0x4B] + [
                0x9D, 0x6A, 0x6B, 0x1C, 0x0E, 0x2F, 0x3A, 0x41,
            ])
        #expect(Array(hd[40..<42]) == [0x02, 0x02])
        let path = "\\EFI\\Microsoft\\Boot\\bootmgfw.efi"
        let file = UEFIDevicePathNode.filePath(path).encoded
        #expect(Array(file.prefix(2)) == [0x04, 0x04] && file.count == 4 + (path.utf16.count + 1) * 2)
        #expect(Int(file[2]) | Int(file[3]) << 8 == file.count && Array(file.suffix(2)) == [0, 0])
        let load = option.loadOption
        let description = Data("Windows Boot Manager\0".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        #expect(load.subdata(in: 6..<6 + description.count) == description)
        #expect(load.suffix(4) == Data([0x7F, 0xFF, 4, 0]))
        #expect(load.dropFirst(6 + description.count).prefix(hd.count) == hd)
    }

    @Test func bootFirstPutsBoot0000BeforeTheFirmwaresOptions() throws {
        var store = try FirmwareVariableStore(image: FirmwareVariableStoreTests.blank())
        var order = Data()
        order.append(little: UInt16(1))
        order.append(little: UInt16(0))
        order.append(little: UInt16(2))
        store.set(FirmwareVariableStoreTests.variable("BootOrder", [UInt8](order)))
        store.bootFirst(.windowsBootManager(Self.boot), number: 0)
        #expect(store["BootOrder", SecureBoot.globalVariable]?.data == Data([0, 0, 1, 0, 2, 0]))
        #expect(
            store["Boot0000", SecureBoot.globalVariable]?.data
                == UEFIBootOption.windowsBootManager(Self.boot).loadOption)
        var empty = try FirmwareVariableStore(image: FirmwareVariableStoreTests.blank())
        empty.bootFirst(.windowsBootManager(Self.boot), number: 0)
        #expect(empty["BootOrder", SecureBoot.globalVariable]?.data == Data([0, 0]))
    }
}
