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
                hasTPM: true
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

    // The generic event device's edge-triggered GSI 41 makes it tell the power button that it was pressed.
    @Test func describesAPowerButton() throws {
        let files = ACPITables(
            cpuCount: 1, redistributorSize: 0x20000, messageFrameSize: 0x10000, messageInterrupts: 96..<160,
            hasTPM: false
        ).files()
        let tables = try #require(files.first { $0.name == ACPITables.tablesFile }).data
        #expect(tables.firstRange(of: Data(AML.eisaID("PNP0C0C"))) != nil)
        #expect(tables.firstRange(of: Data(AML.string("ACPI0013"))) != nil)
        #expect(tables.firstRange(of: Data([0x89, 6, 0, 0x03, 1, 41, 0, 0, 0])) != nil)
        #expect(tables.firstRange(of: Data([0x86, 0x5C, 0x2E] + Array("_SB_PWRB".utf8) + [0x0A, 0x80])) != nil)
    }

    @Test func encodesAMLAsTheSpecificationDoes() {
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
