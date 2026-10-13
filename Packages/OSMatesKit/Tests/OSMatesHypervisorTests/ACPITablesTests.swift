import Foundation
import Testing

@testable import OSMatesHypervisor

@Suite struct ACPITablesTests {
    // The tables at the addresses a firmware would put them, after running the loader's commands as EDK2 does.
    struct Loaded {
        var blobs: [String: (address: UInt64, data: Data)] = [:]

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
                    blobs[file] = (next, data)
                    next += 0x10_0000
                case 2:
                    let pointee = command.name(at: 60)
                    let offset = Int(command.integer(UInt32.self, at: 116))
                    var blob = try #require(blobs[file])
                    let value = blob.data.integer(UInt64.self, at: offset) + (try #require(blobs[pointee])).address
                    blob.data.replaceSubrange(offset..<offset + 8, with: AML.bytes(value))
                    blobs[file] = blob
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
                cpuCount: 4, redistributorSize: 4 * 0x20000, messageFrameSize: 0x10000, messageInterrupts: 96..<160,
                hasTPM: true, batterySerial: Self.serial
            ).files())
        let rootPointer = try #require(loaded.blobs[ACPITables.rootPointerFile]?.data)
        #expect(String(decoding: rootPointer[0..<8], as: UTF8.self) == "RSD PTR ")
        #expect(rootPointer[0..<20].reduce(0, &+) == 0)
        #expect(rootPointer.reduce(0, &+) == 0)

        let xsdt = try #require(loaded.table(at: rootPointer.integer(UInt64.self, at: 24)))
        #expect(String(decoding: xsdt[0..<4], as: UTF8.self) == "XSDT")
        var signatures: [String] = []
        for offset in stride(from: 36, to: xsdt.count, by: 8) {
            let table = try #require(loaded.table(at: xsdt.integer(UInt64.self, at: offset)))
            #expect(table.reduce(0, &+) == 0)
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
        #expect(signatures == ["FACP", "APIC", "GTDT", "MCFG", "SPCR", "TPM2"])
    }

    static let serial = "0123456789AB"

    static func dsdt(serial: String = serial) throws -> Data {
        let files = ACPITables(
            cpuCount: 1, redistributorSize: 0x20000, messageFrameSize: 0x10000, messageInterrupts: 96..<160,
            hasTPM: false, batterySerial: serial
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

extension Data {
    fileprivate func integer<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }

    fileprivate func name(at offset: Int) -> String {
        String(decoding: self[offset..<offset + 56].prefix { $0 != 0 }, as: UTF8.self)
    }
}
