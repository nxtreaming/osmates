import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// A macOS disk is a valid primary GPT of 512-byte blocks with Apple_APFS_ISC and Apple_APFS; the containers are not
// read (ADR-0147 point 1).
@Suite struct MacOSBootCheckTests {
    func check(_ disk: Data) -> MacBoot? {
        MacOSBootCheck.check(size: UInt64(disk.count)) { offset, count in
            disk.subdata(in: Int(offset)..<min(disk.count, Int(offset) + count))
        }
    }

    @Test func findsISCAndContainer() throws {
        let boot = try #require(check(SyntheticDisk.macOSDisk()))
        #expect(boot.container == 2 && boot.firstLBA == 2112 && boot.blocks == 2048 && boot.hasRecovery)
        #expect(boot.partitionGUID == SyntheticDisk.fixedUUID(2))
    }

    @Test func refusesWithoutISC() {
        #expect(check(SyntheticDisk.macOSDisk(isc: false)) == nil)
        #expect(check(SyntheticDisk.windowsDisk()) == nil)
        #expect(check(SyntheticDisk.linuxDisk()) == nil)
    }

    @Test func refusesA4096ByteSectorTable() {
        let size = 32 << 20
        var disk = Data(count: size)
        let entries = [
            SyntheticGPT.Entry(type: PartitionType.appleAPFSISC, id: UUID(), first: 6, last: 100),
            SyntheticGPT.Entry(type: PartitionType.appleAPFS, id: UUID(), first: 101, last: 2000),
        ]
        for write in SyntheticGPT.writes(sectorSize: 4096, diskSize: UInt64(size), entries: entries) {
            disk.replaceSubrange(Int(write.offset)..<Int(write.offset) + write.bytes.count, with: write.bytes)
        }
        #expect(check(disk) == nil)
    }

    @Test func refusesADamagedHeader() {
        var disk = SyntheticDisk.macOSDisk()
        disk[512 + 30] ^= 0xFF
        #expect(check(disk) == nil)
        var array = SyntheticDisk.macOSDisk()
        array[1024 + 40] ^= 0xFF
        #expect(check(array) == nil)
    }

    // The survey's order: Windows first, then macOS, then the arm64 removable loader (ADR-0147 point 1).
    @Test func theImportsCheckTellsEachSystem() throws {
        func detect(_ disk: Data) throws(ImportProblem) -> GuestOperatingSystem {
            try ImportBootCheck.detect(
                size: UInt64(disk.count), read: { disk.subdata(in: Int($0)..<Int($0) + $1) }, file: "disk.img"
            ).system
        }
        #expect(try detect(SyntheticDisk.windowsDisk()) == .windows)
        #expect(try detect(SyntheticDisk.macOSDisk()) == .macOS)
        #expect(try detect(SyntheticDisk.linuxDisk()) == .linux)
        #expect(throws: ImportProblem.linuxBootEntryOnly) { try detect(SyntheticDisk.linuxDisk(removable: false)) }
        #expect(throws: ImportProblem.x86System(.linux)) { try detect(SyntheticDisk.linuxDisk(x86: true)) }
        #expect(throws: ImportProblem.x86System(.windows)) { try detect(SyntheticDisk.windowsDisk(machine: 0x8664)) }
        #expect(throws: ImportProblem.nothingStarts(file: "disk.img")) { try detect(Data(count: 4 << 20)) }
        let linux = SyntheticDisk.linuxDisk()
        #expect(throws: ImportProblem.nothingStarts(file: "x")) {
            try ImportBootCheck.check(
                .macOS, size: UInt64(linux.count), read: { linux.subdata(in: Int($0)..<Int($0) + $1) }, file: "x")
        }
    }
}
