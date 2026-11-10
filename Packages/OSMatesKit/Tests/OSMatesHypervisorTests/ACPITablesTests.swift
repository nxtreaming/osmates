import Foundation
import Testing

@testable import OSMatesHypervisor

@Suite struct ACPITablesTests {
    // The tables at the addresses a firmware would put them, after running the loader's commands as EDK2 does.
    struct Loaded {
        var blobs: [String: (address: UInt64, data: Data)] = [:]
        // What WRITE_POINTER commands write into guest-writable files, by file.
        var written: [String: (offset: Int, value: UInt64, size: Int)] = [:]

        init(_ files: [FirmwareConfiguration.File]) throws {
            let byName = Dictionary(uniqueKeysWithValues: files.map { ($0.name, $0.data) })
            let commands = try #require(byName[ACPITables.loaderFile])
            var next: UInt64 = 0x1_0000_0000
            for start in stride(from: 0, to: commands.count, by: 128) {
                let command = commands.subdata(in: start..<start + 128)
                let type = command.integer(UInt32.self, at: 0)
                let file = command.name(at: 4)
                switch type {
                case 1:
                    let data = try #require(byName[file])
                    // Below 4 GiB, as EDK2 allocates a blob a 32-bit pointer refers to.
                    let alignment = UInt64(command.integer(UInt32.self, at: 60))
                    let low = alignment == 4096
                    blobs[file] = (low ? 0x4800_0000 : next, data)
                    if !low { next += 0x10_0000 }
                case 2:
                    let pointee = command.name(at: 60)
                    let offset = Int(command.integer(UInt32.self, at: 116))
                    let size = Int(command[command.startIndex + 120])
                    var blob = try #require(blobs[file])
                    let address = (try #require(blobs[pointee])).address
                    if size == 4 {
                        let value = UInt64(blob.data.integer(UInt32.self, at: offset)) + address
                        try #require(value <= UInt32.max, "a 32-bit pointer to a blob below 4 GiB")
                        blob.data.replaceSubrange(offset..<offset + 4, with: AML.bytes(UInt32(value)))
                    } else {
                        let value = blob.data.integer(UInt64.self, at: offset) + address
                        blob.data.replaceSubrange(offset..<offset + 8, with: AML.bytes(value))
                    }
                    blobs[file] = blob
                case 4:
                    let source = command.name(at: 60)
                    let destination = Int(command.integer(UInt32.self, at: 116))
                    let offset = UInt64(command.integer(UInt32.self, at: 120))
                    let size = Int(command[command.startIndex + 124])
                    written[file] = (destination, (try #require(blobs[source])).address + offset, size)
                case 3:
                    let result = Int(command.integer(UInt32.self, at: 60))
                    let range =
                        Int(
                            command.integer(UInt32.self, at: 64))..<Int(
                            command.integer(UInt32.self, at: 64) + command.integer(UInt32.self, at: 68))
                    var blob = try #require(blobs[file])
                    blob.data[result] = 0
                    blob.data[result] = 0 &- blob.data[range].reduce(0, &+)
                    blobs[file] = blob
                default:
                    Issue.record("unknown loader command \(type)")
                }
            }
        }

        func table(at address: UInt64) -> Data? {
            for (address:base, data:data) in blobs.values where address >= base && address < base + UInt64(data.count) {
                let offset = Int(address - base)
                let length = Int(data.integer(UInt32.self, at: offset + 4))
                return data.subdata(in: offset..<offset + length)
            }
            return nil
        }
    }

    @Test func pointsFromTheRootToEveryTableWithValidChecksums() throws {
        let loaded = try Loaded(
            ACPITables(
                cpuCount: 4, caches: ProcessorCacheTests.thisMac, redistributorRegion: HypervisorLimitsTests.region,
                messageFrameSize: 0x10000, messageInterrupts: 96..<160, tpm: .fifo, batterySerial: Self.serial
            ).files())
        let rootPointer = try #require(loaded.blobs[ACPITables.rootPointerFile]?.data)
        #expect(String(decoding: rootPointer[0..<8], as: UTF8.self) == "RSD PTR ")
        #expect(rootPointer[0..<20].reduce(0, &+) == 0)
        #expect(rootPointer.reduce(0, &+) == 0)
        #expect(String(decoding: rootPointer[9..<15], as: UTF8.self) == "OSMATE", "the OEM ID")

        let xsdt = try #require(loaded.table(at: rootPointer.integer(UInt64.self, at: 24)))
        #expect(String(decoding: xsdt[0..<4], as: UTF8.self) == "XSDT")
        var signatures: [String] = []
        for offset in stride(from: 36, to: xsdt.count, by: 8) {
            let table = try #require(loaded.table(at: xsdt.integer(UInt64.self, at: offset)))
            #expect(table.reduce(0, &+) == 0)
            // The OEM ID, the OEM table ID and the creator ID (ADR-0057).
            #expect(String(decoding: table[10..<24] + table[28..<32], as: UTF8.self) == "OSMATEOSMATES OSMA")
            signatures.append(String(decoding: table[0..<4], as: UTF8.self))
            if signatures.last == "FACP" {
                let dsdt = try #require(loaded.table(at: table.integer(UInt64.self, at: 140)))
                #expect(String(decoding: dsdt[0..<4], as: UTF8.self) == "DSDT")
                #expect(dsdt.reduce(0, &+) == 0)
                #expect(table.integer(UInt32.self, at: 112) == 1 << 20, "hardware reduced")
            }
            if signatures.last == "TPM2" {
                #expect(table.count == 64)
                #expect(table.integer(UInt32.self, at: 48) == 6, "the FIFO interface's start method")
            }
            if signatures.last == "APIC" {
                #expect(table.count == 44 + 4 * 80 + 24 + 16 + 24)
            }
        }
        #expect(signatures == ["FACP", "APIC", "PPTT", "GTDT", "MCFG", "SPCR", "DBG2", "TPM2"])
        #expect(!signatures.contains("IORT"), "no ITS and no SMMU to map")
    }

    static let serial = "0123456789AB"

    static func dsdt(serial: String = serial) throws -> Data {
        let files = ACPITables(
            cpuCount: 1, caches: [], redistributorRegion: HypervisorLimitsTests.region, messageFrameSize: 0x10000,
            messageInterrupts: 96..<160, tpm: nil, batterySerial: serial
        ).files()
        return try #require(files.first { $0.name == ACPITables.tablesFile }).data
    }

    // The hex of what ACPICA's iasl 20260930 compiles without its name path optimization (-on).
    static func compiled(_ hex: String) -> Data {
        let digits = Array(hex.filter(\.isHexDigit))
        return Data(
            stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...$0 + 1]), radix: 16) ?? 0 })
    }

    // Device (GED): the edge-triggered GSI 41, EREG with ESEL at 0x09080000, and a serialized _EVT that notifies by
    // ESEL's bits.
    static let eventDevice = compiled(
        """
        5B824A0B 4745445F 085F4849 440D4143 50493030 31330008 5F554944 00085F43 5253110E 0A0B8906 00030129 00000079
        005B8045 52454700 0C000008 090A045B 810B4552 45474345 53454C20 144F065F 45565409 70455345 4C60A016 937B600A
        02000A02 865C2E5F 53425F50 5752420A 80A01893 7B600B00 02000B00 02865C2E 5F53425F 42415430 0A81A018 937B600B
        0001000B 0001865C 2E5F5342 5F424154 300A80A0 18937B60 0B000400 0B000486 5C2E5F53 425F4144 50300A80
        """)

    // OperationRegion (PSUP, SystemMemory, 0x090D0000, 20) and its field of BSTA, BRTE, BCRG, PWRS and PSTA.
    static let powerSupply = compiled(
        """
        5B805053 5550000C 00000D09 0A14
        5B811F50 53555003 42535441 20425254 45204243 52472050 57525320 50535441 20
        """)

    // Device (BAT0) with _HID, _UID, _PCL, _STA, _BIX for serial 0123456789AB, _BST and _BTP.
    static let battery = compiled(
        """
        5B82470E 42415430 085F4849 440C41D0 0C0A085F 55494400 085F5043 4C120701 5C5F5342 5F14155F 53544100 A47D5053
        54417B42 5354410A 10000014 44075F42 495800A4 124B0614 00000B10 270B1027 010BE02E 0BE80300 0CFFFFFF FF0C1873
        01000CFF FFFFFF0C FFFFFFFF 0CFFFFFF FF0CFFFF FFFF0A64 0A190D4F 534D6174 65732056 69727475 616C2042 61747465
        7279000D 30313233 34353637 38394142 000D4C49 4F4E000D 4F534D61 74657300 14315F42 53540070 12080400 00000BE0
        2E607B42 5354410A 07886000 00704252 54458860 01007042 43524788 600A0200 A4601406 5F425450 01
        """)

    // Device (ADP0) with _HID, _UID, _PCL, _STA and _PSR.
    static let adapter = compiled(
        """
        5B823F41 44503008 5F484944 0D414350 49303030 3300085F 55494400 085F5043 4C120701 5C5F5342 5F140B5F 53544100
        A4505354 41140B5F 50535200 A4505752 53
        """)

    // The generic event device's one edge-triggered interrupt, GSI 41, runs _EVT, which reads the event selector and
    // tells the power button that it was pressed on bit 1 (ADR-0027, ADR-0050).
    @Test func pressesThePowerButtonThroughTheEventSelector() throws {
        let tables = try Self.dsdt()
        let button = AML.device(
            "PWRB", AML.declare("_HID", AML.eisaID("PNP0C0C")), AML.declare("_UID", AML.integer(0)))
        #expect(tables.firstRange(of: Data(button + Self.eventDevice)) != nil)
        let interrupt = Data([0x89, 6, 0, 0x03, 1, 41, 0, 0, 0])
        #expect(Self.eventDevice.ranges(of: interrupt).count == 1)
        #expect(tables.ranges(of: interrupt).count == 1)
    }

    // A battery and an AC adapter whose _STA, _BST and _PSR read the power supply's registers, and whose _BIX is
    // normalized to 10,000 mWh; the DSDT depends on the machine alone (ADR-0050).
    @Test func describesTheBatteryAndTheAdapter() throws {
        let tables = try Self.dsdt()
        #expect(tables.firstRange(of: Self.powerSupply) != nil)
        #expect(tables.firstRange(of: Self.battery) != nil)
        #expect(tables.firstRange(of: Self.adapter) != nil)
        let information = try #require(tables.firstRange(of: Data("_BIX".utf8))).upperBound
        // No arguments; Return, Package, its PkgLength, 20 elements: revision 0, power unit 0, and a design and last
        // full charge capacity of 10,000.
        #expect(
            Array(tables[information..<information + 14])
                == [0x00, 0xA4, 0x12, 0x4B, 0x06, 0x14, 0x00, 0x00, 0x0B, 0x10, 0x27, 0x0B, 0x10, 0x27])
        for text in ["OSMates Virtual Battery", Self.serial, "LION", "OSMates"] {
            #expect(tables.firstRange(of: Data(AML.string(text))) != nil, "\(text)")
        }
        #expect(try Self.dsdt() == tables)
        #expect(try Self.dsdt(serial: "BA9876543210") != tables)
    }

    // QEMU's tpm_build_ppi_acpi over the region at 0x0C005000, from OperationRegion TPP2 to the end of _DSM.
    static let physicalPresence = compiled(
        """
        5B805450 5032000C 0051000C 0A5A5B81 24545050 32005050 494E0850 50495020 50505250 20505052 51205050 524D204C
        50505220 5B805450 5033000C 5A51000C 015B810B 54505033 014D4F56 56081432 5450464E 09A00992 95680B00 01A4005B
        80545050 3100720C 0050000C 6800015B 810B5450 50310154 50504608 A4545050 46085450 4D321204 02000008 54504D33
        12050300 00001445 185F4453 4D0CA047 14936811 130A10A6 FADD3D1B 36B44EA4 248D1008 9D1653A0 0B936A00 A411050A
        02FF01A0 0A936A01 A40D312E 3300A02C 936A0A02 7083886B 00006070 5450464E 6061A00A 937B610A 070000A4 01706050
        50525170 00505052 4DA400A0 3F936A0A 03A01593 69017050 50525188 54504D32 0100A454 504D32A0 2393690A 02705050
        52518854 504D3301 00705050 524D8854 504D330A 0200A454 504D33A0 08936A0A 04A40A02 A023936A 0A05704C 50505288
        54504D33 01007050 50525088 54504D33 0A0200A4 54504D33 A008936A 0A06A40A 03A04505 936A0A07 7083886B 00006070
        5450464E 6061A00A 937B610A 070000A4 01A00C93 7B610A07 000A02A4 0A03A010 93690170 60505052 51700050 50524DA0
        1593690A 02706050 50525170 83886B01 00505052 4DA400A0 19936A0A 08708388 6B000060 70545046 4E6061A4 7B610A07
        00A41103 0100A035 93681113 0A10ED54 603713CC 7546901C 4756D7F2 D45DA009 936A00A4 11030103 A013936A 01708388
        6B000060 70604D4F 5656A400
        """)

    // As on QEMU's virt machine; without a TPM none of it (ADR-0051).
    @Test func describesThePhysicalPresenceInterface() throws {
        #expect(Data(ACPITables.physicalPresence(base: 0x0C00_5000)) == Self.physicalPresence)
        let loaded = try Loaded(
            ACPITables(
                cpuCount: 1, caches: [], redistributorRegion: HypervisorLimitsTests.region, messageFrameSize: 0x10000,
                messageInterrupts: 96..<160, tpm: .fifo, batterySerial: Self.serial
            ).files())
        let tables = try #require(loaded.blobs[ACPITables.tablesFile]?.data)
        let device = try #require(tables.firstRange(of: Data("TPM0".utf8)))
        let presence = try #require(tables.firstRange(of: Self.physicalPresence))
        #expect(presence.lowerBound > device.upperBound)
        for uuid in ["3DDDFAA6-361B-4EB4-A424-8D10089D1653", "376054ED-CC13-4675-901C-4756D7F2D45D"] {
            #expect(tables.firstRange(of: Data(AML.uuid(uuid))) != nil)
        }
        #expect(
            tables.firstRange(of: Data(AML.operationRegion("TPP2", systemMemory: 0x0C00_5100, length: 0x5A))) != nil)
        #expect(tables.firstRange(of: Data(AML.operationRegion("TPP3", systemMemory: 0x0C00_515A, length: 1))) != nil)
        #expect(tables.firstRange(of: Data(Array("_DSM".utf8) + [0x0C])) != nil, "serialized, with 4 arguments")
        #expect(try Self.dsdt().firstRange(of: Data("TPP2".utf8)) == nil)
    }

    @Test func encodesAMLAsTheSpecificationDoes() {
        #expect(
            AML.operationRegion("EREG", systemMemory: 0x0908_0000, length: 4)
                == [0x5B, 0x80] + Array("EREG".utf8) + [0x00, 0x0C, 0x00, 0x00, 0x08, 0x09, 0x0A, 0x04])
        #expect(
            AML.field("EREG", update: .writeAsZeros, ["ESEL"])
                == [0x5B, 0x81, 0x0B] + Array("EREG".utf8) + [0x43] + Array("ESEL".utf8) + [0x20])
        #expect(
            Array(AML.field("PSUP", update: .preserve, ["BSTA", "BRTE", "BCRG", "PWRS", "PSTA"]).prefix(8))
                == [0x5B, 0x81, 0x1F] + Array("PSUP".utf8) + [0x03])
        #expect(AML.method("_EVT", arguments: 1, serialized: true) == [0x14, 0x06] + Array("_EVT".utf8) + [0x09])
        #expect(
            AML.field("TPP2", access: .any, update: .preserve, [("PPIN", 8), ("PPIP", 32)])
                == [0x5B, 0x81, 0x10] + Array("TPP2".utf8) + [0x00] + Array("PPIN".utf8) + [8] + Array("PPIP".utf8)
                + [32])
        #expect(
            AML.field("TPP3", access: .byte, update: .preserve, [("MOVV", 8)])
                == [0x5B, 0x81, 0x0B] + Array("TPP3".utf8) + [0x01] + Array("MOVV".utf8) + [8])
        #expect(
            AML.add(AML.integer(0x0C00_5000), AML.argument(0), into: AML.nullName) == [
                0x72, 0x0C, 0x00, 0x50, 0x00, 0x0C, 0x68, 0x00,
            ])
        #expect(AML.not(AML.lessThan(AML.argument(0), AML.integer(0x100))) == [0x92, 0x95, 0x68, 0x0B, 0x00, 0x01])
        #expect(AML.derefOf(AML.index(AML.argument(3), AML.integer(0))) == [0x83, 0x88, 0x6B, 0x00, 0x00])
        #expect(AML.call("TPFN", AML.local(0)) == Array("TPFN".utf8) + [0x60])
        #expect(AML.local(0) == [0x60])
        #expect(AML.index(AML.local(0), AML.integer(1)) == [0x88, 0x60, 0x01, 0x00])
        #expect(AML.packageLength(10) == [11])
        #expect(AML.packageLength(62) == [63])
        // 63 content bytes need a two-byte PkgLength: 65 = 0x41.
        #expect(AML.packageLength(63) == [0x41, 0x04])
        #expect(AML.packageLength(4093) == [0x4F, 0xFF])
        #expect(AML.packageLength(4094) == [0x81, 0x00, 0x01])
        #expect(AML.name("\\_SB.PCI0") == [0x5C, 0x2E] + Array("_SB_PCI0".utf8))
        #expect(AML.name("CDW1") == Array("CDW1".utf8))
        #expect(AML.name("\\_SB.PCI0.RES0") == [0x5C, 0x2F, 3] + Array("_SB_PCI0RES0".utf8))
        #expect(AML.eisaID("PNP0A08") == [0x0C, 0x41, 0xD0, 0x0A, 0x08])
        #expect(AML.integer(0x1F) == [0x0A, 0x1F])
        #expect(AML.integer(0x1_0000) == [0x0C, 0x00, 0x00, 0x01, 0x00])
        #expect(
            AML.uuid("33DB4D5B-1FF7-401C-9657-7441C03DD766")
                == [
                    0x11, 0x13, 0x0A, 0x10, 0x5B, 0x4D, 0xDB, 0x33, 0xF7, 0x1F, 0x1C, 0x40, 0x96, 0x57, 0x74, 0x41,
                    0xC0,
                    0x3D, 0xD7, 0x66,
                ])
    }
}

// MARK: - VM Generation ID (ADR-0064)

extension ACPITablesTests {
    // The tables and the counter's files, as fw_cfg gives them; the loader never writes the address file here.
    static func generationFiles() -> [FirmwareConfiguration.File] {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 4096)
        defer { pointer.deallocate() }
        let counter = GenerationCounter(
            memory: GuestMemory(base: 0x4000_0000, size: 4096, pointer: pointer), generation: .random(onVolume: nil))
        return ACPITables(
            cpuCount: 1, caches: [], redistributorRegion: HypervisorLimitsTests.region, messageFrameSize: 0x10000,
            messageInterrupts: 96..<160, tpm: nil, batterySerial: serial, hasGenerationCounter: true
        ).files() + counter.files
    }

    // Device (VGEN) as QEMU's vmgenid has it but for the _HID, by ACPI 6.5's encoding of this ASL, checked by hand:
    // Name (_HID, "OSMT0001"), Name (_CID, "VM_Gen_Counter"), Name (_DDN, "VM_Gen_Counter"),
    // Method (_STA) { If (\VGIA == Zero) { Return (Zero) } Return (0x0F) }, Name (VADR, Package (2) { Zero, Zero }),
    // Method (ADDR, 0, Serialized) { Add (\VGIA, 0x28, Index (VADR, Zero)) Return (VADR) }.
    static let generationDevice = compiled(
        """
        5B824907 5647454E 085F4849 440D4F53 4D543030 30310008 5F434944 0D564D5F 47656E5F 436F756E 74657200 085F4444
        4E0D564D 5F47656E 5F436F75 6E746572 0014145F 53544100 A00A935C 56474941 00A400A4 0A0F0856 41445212 04020000
        141A4144 44520872 5C564749 410A2888 56414452 0000A456 414452
        """)

    // If ((Local0 & 0x0800) == 0x0800) { Notify (\_SB.VGEN, 0x80) }, the event selector's bit 11.
    static let generationEvent = compiled("A018937B 600B0008 000B0008 865C2E5F 53425F56 47454E0A 80")

    @Test func describesTheGenerationCounter() throws {
        let tables = try #require(Self.generationFiles().first { $0.name == ACPITables.tablesFile }).data
        #expect(tables.firstRange(of: Self.generationDevice) != nil)
        #expect(tables.firstRange(of: Self.generationEvent) != nil)
        // VGIA, a DWordConst of the DSDT's body the loader patches, at the start of its body.
        let dsdt = try #require(tables.firstRange(of: Data("DSDT".utf8))).lowerBound
        #expect(Array(tables[dsdt + 36..<dsdt + 42]) == [0x08] + Array("VGIA".utf8) + [0x0C])
        #expect(ACPITables.generationAddressOffset == 6)
    }

    @Test func linksTheGenerationBlob() throws {
        let files = Self.generationFiles()
        let commands = try #require(files.first { $0.name == ACPITables.loaderFile }).data
        let kinds = stride(from: 0, to: commands.count, by: 128).map { start in
            (commands.integer(UInt32.self, at: start), commands.name(at: start + 4), start)
        }
        let allocation = try #require(kinds.firstIndex { $0.0 == 1 && $0.1 == GenerationCounter.blobFile })
        let pointer = try #require(
            kinds.firstIndex { $0.0 == 2 && commands.name(at: $0.2 + 60) == GenerationCounter.blobFile })
        let checksum = try #require(kinds.firstIndex { $0.0 == 3 })
        #expect(allocation < pointer && pointer < checksum, "allocated, then patched into the DSDT before its checksum")
        let loaded = try Loaded(files)
        let blob = try #require(loaded.blobs[GenerationCounter.blobFile])
        let tables = try #require(loaded.blobs[ACPITables.tablesFile]?.data)
        let dsdt = try #require(tables.firstRange(of: Data("DSDT".utf8))).lowerBound
        #expect(UInt64(tables.integer(UInt32.self, at: dsdt + 42)) == blob.address, "VGIA")
        #expect(tables[dsdt..<dsdt + Int(tables.integer(UInt32.self, at: dsdt + 4))].reduce(0, &+) == 0)
        let written = try #require(loaded.written[GenerationCounter.addressFile])
        #expect(written.offset == 0 && written.size == 8)
        #expect(written.value == blob.address + UInt64(GenerationCounter.valueOffset))
        #expect(blob.data == Data(count: GenerationCounter.blobSize))
    }

    @Test func leavesTheCounterOutWithoutAGeneration() throws {
        let tables = try Self.dsdt()
        #expect(tables.firstRange(of: Data("VGEN".utf8)) == nil)
        #expect(tables.firstRange(of: Data("VGIA".utf8)) == nil)
        let files = ACPITables(
            cpuCount: 1, caches: [], redistributorRegion: HypervisorLimitsTests.region, messageFrameSize: 0x10000,
            messageInterrupts: 96..<160, tpm: nil, batterySerial: Self.serial
        ).files()
        let commands = try #require(files.first { $0.name == ACPITables.loaderFile }).data
        #expect(commands.firstRange(of: Data(GenerationCounter.blobFile.utf8)) == nil)
    }
}

// MARK: - Processors and the debug port (ADR-0076)

extension ACPITablesTests {
    // The XSDT's tables and the DSDT, by signature.
    static func tables(
        cpuCount: Int, caches: [ProcessorCache] = ProcessorCacheTests.thisMac, tpm: TPMInterfaceKind? = nil
    ) throws -> [String: Data] {
        let loaded = try Loaded(
            ACPITables(
                cpuCount: cpuCount, caches: caches, redistributorRegion: HypervisorLimitsTests.region,
                messageFrameSize: 0x10000, messageInterrupts: 96..<160, tpm: tpm, batterySerial: serial
            ).files())
        let rootPointer = try #require(loaded.blobs[ACPITables.rootPointerFile]?.data)
        let xsdt = try #require(loaded.table(at: rootPointer.integer(UInt64.self, at: 24)))
        var tables: [String: Data] = [:]
        for offset in stride(from: 36, to: xsdt.count, by: 8) {
            let table = try #require(loaded.table(at: xsdt.integer(UInt64.self, at: offset)))
            tables[String(decoding: table[0..<4], as: UTF8.self)] = Data(table)
        }
        let fixed = try #require(tables["FACP"])
        let dsdt: Data = try #require(loaded.table(at: fixed.integer(UInt64.self, at: 140)))
        tables["DSDT"] = dsdt
        return tables
    }

    // Byte for byte, as Windows' PCR 1 measures them: the FIFO's and the CRB's (ADR-0105), each with its interrupt on
    // SPI 10, level-triggered and active high (ADR-0022).
    @Test(
        arguments: zip(
            [TPMInterfaceKind.fifo, .commandResponseBuffer],
            [
                (controlArea: [UInt8](repeating: 0, count: 8), startMethod: UInt8(6), length: UInt8(0x50)),
                (controlArea: [0x40, 0, 0, 0x0C, 0, 0, 0, 0], startMethod: 7, length: 0x10),
            ]))
    func describesTheTPMsInterface(
        _ kind: TPMInterfaceKind, expected: (controlArea: [UInt8], startMethod: UInt8, length: UInt8)
    ) throws {
        let tables = try Self.tables(cpuCount: 1, caches: [], tpm: kind)
        let tpm2 = try #require(tables["TPM2"])
        #expect(tpm2.count == 64 && tpm2[8] == 4, "64 bytes, revision 4")
        #expect(
            [UInt8](tpm2[36..<64])
                == [0, 0, 0, 0] + expected.controlArea + [expected.startMethod, 0, 0, 0]
                + [UInt8](repeating: 0, count: 12))
        let dsdt = try #require(tables["DSDT"])
        // Memory32Fixed, read-write, at 0x0C00_0000.
        let resource = Data([0x86, 0x09, 0x00, 0x01, 0x00, 0x00, 0x00, 0x0C, 0x00, expected.length, 0x00, 0x00])
        let interrupt = Data([0x89, 0x06, 0x00, 0x01, 0x01, 42, 0, 0, 0])
        let device = try #require(dsdt.firstRange(of: Data("TPM0".utf8)))
        let crs = try #require(dsdt.firstRange(of: resource + interrupt + [0x79, 0x00]))
        #expect(crs.lowerBound > device.upperBound)
        #expect(dsdt.firstRange(of: Data("MSFT0101".utf8)) != nil)
        #expect(dsdt.firstRange(of: Self.physicalPresence) != nil)
    }

    // As QEMU's virt machine writes it: the package at 36 with the L2, then each vCPU's level 1 instruction and data
    // caches, which point at no next level, and its leaf, whose ACPI processor ID is the vCPU's UID in the MADT.
    @Test func describesTheProcessorTopology() throws {
        let tables = try Self.tables(cpuCount: 4)
        let pptt = try #require(tables["PPTT"])
        #expect(pptt[8] == 2, "revision")
        #expect(pptt.count == 388 && pptt.integer(UInt32.self, at: 4) == 388)
        #expect(pptt.reduce(0, &+) == 0)
        #expect(Data(pptt[36..<60]) == Self.compiled("00180000 11000000 00000000 00000000 01000000 3C000000"))
        #expect(Data(pptt[60..<84]) == Self.compiled("01180000 7F000000 00000000 00004000 00080000 100A8000"))
        #expect(Data(pptt[84..<108]) == Self.compiled("01180000 5F000000 00000000 00000200 00020000 04044000"))
        #expect(Data(pptt[108..<132]) == Self.compiled("01180000 7F000000 00000000 00000100 80000000 08024000"))
        #expect(
            Data(pptt[132..<160]) == Self.compiled("001C0000 0A000000 24000000 00000000 02000000 54000000 6C000000"))
        let madt = try #require(tables["APIC"])
        for index in 0..<4 {
            let leaf = 132 + 76 * index
            #expect(pptt[leaf] == 0 && pptt.integer(UInt32.self, at: leaf + 4) == 0x0A, "vCPU \(index)")
            #expect(pptt.integer(UInt32.self, at: leaf + 12) == UInt32(index), "vCPU \(index)")
            #expect(pptt.integer(UInt32.self, at: leaf + 20) == UInt32(84 + 76 * index), "vCPU \(index)")
            #expect(pptt.integer(UInt32.self, at: leaf + 24) == UInt32(108 + 76 * index), "vCPU \(index)")
            #expect(Data(pptt[84 + 76 * index..<132 + 76 * index]) == Data(pptt[84..<132]), "vCPU \(index)")
            // The GICC's ACPI processor UID, 8 bytes into each 80-byte structure after the MADT's first 44 bytes.
            #expect(madt.integer(UInt32.self, at: 44 + 80 * index + 8) == UInt32(index), "vCPU \(index)")
        }
    }

    // A package and leaves of 20 bytes, with no private resources.
    @Test func describesNoCachesWhenTheVCPUReportsNone() throws {
        let pptt = try #require(try Self.tables(cpuCount: 3, caches: [])["PPTT"])
        #expect(pptt.count == 36 + 20 + 20 * 3)
        #expect(Data(pptt[36..<56]) == Self.compiled("00140000 11000000 00000000 00000000 00000000"))
        for index in 0..<3 {
            let leaf = 56 + 20 * index
            #expect(
                Data(pptt[leaf..<leaf + 20])
                    == Self.compiled("00140000 0A000000 24000000") + Data([UInt8(index), 0, 0, 0, 0, 0, 0, 0]))
        }
    }

    @Test func leavesOutAnAssociativityAbovePPTTsRange() throws {
        let caches =
            Array(ProcessorCacheTests.thisMac.prefix(2)) + [
                ProcessorCache(level: 2, kind: .unified, sets: 64, ways: 512, lineSize: 128)
            ]
        let pptt = try #require(try Self.tables(cpuCount: 1, caches: caches)["PPTT"])
        #expect(pptt.integer(UInt32.self, at: 60 + 4) == 0x7B)
        #expect(pptt.integer(UInt32.self, at: 60 + 12) == 4 << 20)
        #expect(pptt[60 + 20] == 0)
    }

    // The package names its lowest level's caches, each pointing at the next level's within the package, and the
    // leaves' level 1 caches point at none: a unified L2 and L3, then separate L2 caches over a unified L3.
    @Test func chainsTheSharedLevelsWithinThePackage() throws {
        let l3 = ProcessorCache(level: 3, kind: .unified, sets: 32768, ways: 12, lineSize: 128)
        let unified = try #require(try Self.tables(cpuCount: 2, caches: ProcessorCacheTests.thisMac + [l3])["PPTT"])
        #expect(unified.count == 260)
        #expect(Data(unified[36..<60]) == Self.compiled("00180000 11000000 00000000 00000000 01000000 3C000000"))
        #expect(unified.integer(UInt32.self, at: 60 + 8) == 84, "L2")
        #expect(unified.integer(UInt32.self, at: 84 + 8) == 0, "L3")
        #expect(unified.integer(UInt32.self, at: 84 + 12) == 48 << 20, "L3")
        for leaf in [156, 232] {
            #expect(unified.integer(UInt32.self, at: leaf + 16) == 2, "\(leaf)")
            for cache in [unified.integer(UInt32.self, at: leaf + 20), unified.integer(UInt32.self, at: leaf + 24)] {
                #expect(unified.integer(UInt32.self, at: Int(cache) + 8) == 0, "\(leaf)")
            }
        }

        let split = [
            ProcessorCacheTests.thisMac[0], ProcessorCacheTests.thisMac[1],
            ProcessorCache(level: 2, kind: .instruction, sets: 1024, ways: 8, lineSize: 128),
            ProcessorCache(level: 2, kind: .data, sets: 1024, ways: 8, lineSize: 128), l3,
        ]
        let separate = try #require(try Self.tables(cpuCount: 1, caches: split)["PPTT"])
        #expect(
            Data(separate[36..<64]) == Self.compiled("001C0000 11000000 00000000 00000000 02000000 40000000 58000000"))
        #expect(separate.integer(UInt32.self, at: 64 + 4) == 0x5F && separate.integer(UInt32.self, at: 64 + 8) == 112)
        #expect(separate.integer(UInt32.self, at: 88 + 4) == 0x7F && separate.integer(UInt32.self, at: 88 + 8) == 112)
        #expect(separate.integer(UInt32.self, at: 112 + 8) == 0)
        #expect(separate.integer(UInt32.self, at: 136 + 8) == 0 && separate.integer(UInt32.self, at: 160 + 8) == 0)
        #expect(
            separate.integer(UInt32.self, at: 184 + 20) == 136 && separate.integer(UInt32.self, at: 184 + 24) == 160)
    }

    // One PL011, as the SPCR has it, named by its device's full path.
    @Test func describesTheDebugPort() throws {
        let dbg2 = try #require(try Self.tables(cpuCount: 1)["DBG2"])
        #expect(dbg2[8] == 0, "revision")
        #expect(dbg2.count == 92)
        #expect(
            Data(dbg2[36...])
                == Self.compiled(
                    """
                    2C000000 01000000
                    00300001 0A002600 00000000 00800300 00001600 2200
                    00200003 00000009 00000000 00100000
                    """) + Data("\\_SB.COM0\0".utf8))
    }

    // 16 vCPUs in each Aff1 group, in the MADT and the device tree; the PPTT goes on by index.
    @Test func placesSixteenCPUsInEachAffinityGroup() throws {
        let tables = try Self.tables(cpuCount: 20)
        let madt = try #require(tables["APIC"])
        let mpidr = { (index: Int) in madt.integer(UInt64.self, at: 44 + 80 * index + 68) }
        #expect(mpidr(0) == 0 && mpidr(15) == 0x0F && mpidr(16) == 0x100 && mpidr(19) == 0x103)
        let pptt = try #require(tables["PPTT"])
        #expect(pptt.integer(UInt32.self, at: 132 + 76 * 19 + 12) == 19)
        let cpus = try #require(
            MachineDescription(
                cpuCount: 20, memorySize: 1 << 30, distributorSize: 0x10000,
                redistributorRegion: HypervisorLimitsTests.region,
                messageFrameSize: 0x10000, messageInterrupts: 96..<160, tpm: nil
            ).deviceTree().children.first { $0.name == "cpus" })
        let names = cpus.children.map(\.name)
        #expect(names.prefix(16) == ArraySlice((0..<16).map { "cpu@\(String($0, radix: 16))" }))
        #expect(names.suffix(4) == ["cpu@100", "cpu@101", "cpu@102", "cpu@103"])
        let last = try #require(cpus.children.last)
        #expect(last.properties.first { $0.name == "reg" }?.value == Data([0, 0, 1, 3]))
    }
}

extension Data {
    fileprivate func integer<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }

    fileprivate func name(at offset: Int) -> String {
        String(decoding: self[offset..<offset + 56].prefix { $0 != 0 }, as: UTF8.self)
    }
}
