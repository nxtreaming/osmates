import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesHypervisor

@Suite struct SMBIOSTablesTests {
    // The structures as SmbiosPlatformDxe walks them: each with its strings, until type 127.
    struct Installed {
        struct Structure {
            var bytes: [UInt8]
            var length: Int
            var strings: [String]

            var type: UInt8 { bytes[0] }
            var handle: UInt16 { word(at: 2) }

            func word(at offset: Int) -> UInt16 { UInt16(integer(at: offset, size: 2)) }
            func dword(at offset: Int) -> UInt32 { UInt32(integer(at: offset, size: 4)) }
            func qword(at offset: Int) -> UInt64 { integer(at: offset, size: 8) }

            func string(at offset: Int) -> String? {
                let number = Int(bytes[offset])
                return number == 0 || number > strings.count ? nil : strings[number - 1]
            }

            private func integer(at offset: Int, size: Int) -> UInt64 {
                (0..<size).reduce(0) { $0 | UInt64(bytes[offset + $1]) << (8 * $1) }
            }
        }

        var structures: [Structure] = []

        init(_ tables: [UInt8]) throws {
            var offset = 0
            while true {
                try #require(offset + 4 <= tables.count, "a structure past the end")
                let length = Int(tables[offset + 1])
                var cursor = offset + length
                try #require(length >= 4 && cursor + 2 <= tables.count, "type \(tables[offset]) runs past the end")
                var strings: [String] = []
                if tables[cursor] == 0 {
                    cursor += 2
                } else {
                    while tables[cursor] != 0 {
                        let end = try #require(tables[cursor...].firstIndex(of: 0), "an unterminated string")
                        strings.append(String(decoding: tables[cursor..<end], as: UTF8.self))
                        cursor = end + 1
                        try #require(cursor < tables.count, "strings without their final null")
                    }
                    cursor += 1
                }
                structures.append(Structure(bytes: Array(tables[offset..<cursor]), length: length, strings: strings))
                guard tables[offset] != 127 else {
                    #expect(cursor == tables.count, "type 127 is the last structure")
                    return
                }
                offset = cursor
            }
        }

        subscript(type: UInt8) -> Structure? {
            structures.first { $0.type == type }
        }
    }

    // DSP0134's example of a UUID (7.2.1).
    static let example = "00112233-4455-6677-8899-AABBCCDDEEFF"
    static let test = ProcessorModel(
        manufacturer: "OSMates Test", name: "Test CPU 2468", clockSpeed: 2468, midr: 0x610F_0001)

    func spec(
        _ id: VirtualMachineID, cpuCount: Int = 4, memorySize: UInt64 = 4 << 30, processor: ProcessorModel = .standard
    ) -> VirtualMachineSpec {
        VirtualMachineSpec(
            id: id, name: "windows", cpuCount: cpuCount, memorySize: memorySize,
            boot: .firmware(
                FirmwareBoot(
                    code: URL(filePath: "/firmware.fd"), variables: URL(filePath: "/nvram.bin"), processor: processor)))
    }

    func files(
        cpuCount: Int = 4, memorySize: UInt64 = 4 << 30, caches: [ProcessorCache] = [],
        processor: ProcessorModel = .standard
    ) throws -> (tables: [UInt8], anchor: [UInt8]) {
        let id = try #require(VirtualMachineID(Self.example))
        let files = SMBIOSTables(
            spec: spec(id, cpuCount: cpuCount, memorySize: memorySize, processor: processor), processor: processor,
            caches: caches
        ).files()
        let tables = try #require(files.first { $0.name == SMBIOSTables.tablesFile })
        let anchor = try #require(files.first { $0.name == SMBIOSTables.anchorFile })
        return ([UInt8](tables.data), [UInt8](anchor.data))
    }

    func installed(
        cpuCount: Int = 4, memorySize: UInt64 = 4 << 30, caches: [ProcessorCache] = [],
        processor: ProcessorModel = .standard
    ) throws -> Installed {
        try Installed(files(cpuCount: cpuCount, memorySize: memorySize, caches: caches, processor: processor).tables)
    }

    // DetectSmbiosVersionLib takes a 24-byte SMBIOS 3 entry point whose maximum size is the size of the tables.
    @Test func anchorPassesEDK2sChecks() throws {
        let (tables, anchor) = try files()
        #expect(
            anchor == [
                0x5F, 0x53, 0x4D, 0x33, 0x5F, 0xC3, 0x18, 0x03, 0x01, 0x00, 0x01, 0x00, 0x8E, 0x01, 0x00, 0x00, 0x00,
                0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            ])
        #expect(tables.count == 0x18E)
        #expect(anchor.reduce(0, &+) == 0, "checksum")
    }

    @Test func edk2InstallsEveryStructureUntilTheEnd() throws {
        let (tables, _) = try files()
        let installed = try Installed(tables)
        let end = try #require(installed.structures.last)
        #expect(end.bytes == [127, 4, 0x00, 0x7F, 0, 0])
        let structures = installed.structures.dropLast()
        #expect(structures.map(\.type) == [1, 2, 3, 4, 16, 17, 19, 32])
        #expect(structures.map(\.handle) == structures.map { UInt16($0.type) << 8 })
        #expect(structures.map(\.length) == [0x1B, 0x0F, 0x16, 0x30, 0x17, 0x28, 0x1F, 0x0B])

        let stringFields: [UInt8: [Int]] = [
            1: [0x04, 0x05, 0x06, 0x07, 0x19, 0x1A], 2: [0x04, 0x05, 0x06, 0x07, 0x08, 0x0A],
            3: [0x04, 0x06, 0x07, 0x08, 0x15], 4: [0x04, 0x07, 0x10, 0x20, 0x21, 0x22],
            17: [0x10, 0x11, 0x17, 0x18, 0x19, 0x1A],
        ]
        for structure in structures {
            for field in stringFields[structure.type] ?? [] {
                #expect(Int(structure.bytes[field]) <= structure.strings.count, "type \(structure.type) at \(field)")
            }
            for string in structure.strings {
                #expect(!string.isEmpty && string.utf8.allSatisfy { (0x20..<0x7F).contains($0) }, "\(string)")
            }
        }
    }

    // The UUID's first three fields are little-endian; the serial number is derived from the identifier.
    @Test func describesTheSystemByteForByte() throws {
        let installed = try installed()
        #expect(
            installed[1]?.bytes
                == [
                    0x01, 0x1B, 0x00, 0x01, 0x01, 0x02, 0x00, 0x03, 0x33, 0x22, 0x11, 0x00, 0x55, 0x44, 0x77, 0x66,
                    0x88,
                    0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x06, 0x00, 0x04,
                ] + Array("OSMates\0Virtual Machine Arm64\0489E70FC5533\0Virtual Machine\0\0".utf8))
        #expect(
            installed[2]?.bytes
                == [0x02, 0x0F, 0x00, 0x02, 0x01, 0x02, 0x00, 0x03, 0x00, 0x01, 0x00, 0x00, 0x03, 0x0A, 0x00]
                + Array("OSMates\0Virtual Machine Arm64\0489E70FC5533\0\0".utf8))
        #expect(
            installed[3]?.bytes
                == [
                    0x03, 0x16, 0x00, 0x03, 0x01, 0x01, 0x00, 0x02, 0x00, 0x03, 0x03, 0x03, 0x03, 0x00, 0x00, 0x00,
                    0x00,
                    0x00, 0x00, 0x00, 0x00, 0x00,
                ] + Array("OSMates\0489E70FC5533\0\0".utf8))
    }

    // The machine's processor names the maker, the version, the ID and both speeds (ADR-0096).
    @Test func describesTheProcessor() throws {
        let processor = try #require(try installed(processor: Self.test)[4])
        #expect(processor.string(at: 0x04) == "CPU 0")
        #expect(processor.bytes[0x05] == 0x03, "central processor")
        #expect(processor.bytes[0x06] == 0xFE, "see Processor Family 2")
        #expect(processor.word(at: 0x28) == 0x0101, "ARMv8")
        #expect(processor.string(at: 0x07) == "OSMates Test")
        #expect(processor.dword(at: 0x08) == 0x610F_0001 && processor.dword(at: 0x0C) == 0, "MIDR_EL1, then zero")
        #expect(processor.string(at: 0x10) == "Test CPU 2468")
        #expect(processor.word(at: 0x12) == 0, "External Clock unknown")
        #expect([0x14, 0x16].map { processor.word(at: $0) } == [2468, 2468], "Max Speed and Current Speed")
        #expect(processor.bytes[0x18] == 0x41, "populated and enabled")
        #expect(processor.bytes[0x19] == 0x06, "no upgrade")
        #expect([0x1A, 0x1C, 0x1E].map { processor.word(at: $0) } == [0xFFFF, 0xFFFF, 0xFFFF], "no cache structures")
        #expect(Array(processor.bytes[0x23...0x25]) == [4, 4, 4])
        #expect(processor.word(at: 0x26) == 0x002C, "64-bit, multi-core, execute protection")
        #expect([0x2A, 0x2C, 0x2E].map { processor.word(at: $0) } == [4, 4, 4])

        let large = try #require(try installed(cpuCount: 300)[4])
        #expect(Array(large.bytes[0x23...0x25]) == [0xFF, 0xFF, 0xFF])
        #expect([0x2A, 0x2C, 0x2E].map { large.word(at: $0) } == [0x012C, 0x012C, 0x012C])
        let single = try #require(try installed(cpuCount: 1)[4])
        #expect(single.word(at: 0x26) == 0x0024, "not multi-core")
    }

    // Type 4 as machines had it before ADR-0096, speeds aside: only an ADR changes it (ADR-0096 decision 3).
    @Test func describesTheStandardProcessorByteForByte() throws {
        let processor = try #require(try installed()[4])
        #expect(
            processor.bytes
                == [
                    0x04, 0x30, 0x00, 0x04, 0x01, 0x03, 0xFE, 0x02, 0x00, 0x00, 0x0F, 0x61, 0x00, 0x00, 0x00, 0x00,
                    0x03, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x00, 0x0C, 0x41, 0x06, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
                    0x00, 0x00, 0x00, 0x04, 0x04, 0x04, 0x2C, 0x00, 0x01, 0x01, 0x04, 0x00, 0x04, 0x00, 0x04, 0x00,
                ] + Array("CPU 0\0OSMates\0OSMates Virtual CPU\0\0".utf8))
    }

    // One type 7 for each cache, level by level and instruction before data, as EDK2's processor driver for Arm
    // hardware writes them, and type 4 names the L1 data cache and the L2 (ADR-0076). An L1's size is its 4 vCPUs'
    // total.
    @Test func describesTheCaches() throws {
        let installed = try installed(caches: ProcessorCacheTests.thisMac)
        let caches = installed.structures.filter { $0.type == 7 }
        #expect(installed.structures.map(\.type) == [1, 2, 3, 4, 7, 7, 7, 16, 17, 19, 32, 127])
        #expect(
            caches.map { Array($0.bytes.prefix($0.length)) } == [
                [
                    0x07, 0x1B, 0x00, 0x07, 0x01, 0x80, 0x03, 0x00, 0x02, 0x00, 0x02, 0x02, 0x00, 0x02, 0x00, 0x00,
                    0x02, 0x03, 0x05, 0x00, 0x02, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00,
                ],
                [
                    0x07, 0x1B, 0x01, 0x07, 0x01, 0x80, 0x01, 0x00, 0x01, 0x00, 0x01, 0x02, 0x00, 0x02, 0x00, 0x00,
                    0x02, 0x04, 0x07, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00,
                ],
                [
                    0x07, 0x1B, 0x02, 0x07, 0x01, 0x81, 0x01, 0x00, 0x10, 0x00, 0x10, 0x02, 0x00, 0x02, 0x00, 0x00,
                    0x02, 0x05, 0x08, 0x00, 0x10, 0x00, 0x00, 0x00, 0x10, 0x00, 0x00,
                ],
            ])
        #expect(caches.map(\.strings) == [["L1 Instruction Cache"], ["L1 Data Cache"], ["L2 Cache"]])
        let processor = try #require(installed[4])
        #expect([0x1A, 0x1C, 0x1E].map { processor.word(at: $0) } == [0x0701, 0x0702, 0xFFFF])

        // A 48 MiB L3 of 12 ways: 64 KiB granularity in the 16-bit and 32-bit sizes from 32 MiB.
        let withL3 = try self.installed(
            caches: ProcessorCacheTests.thisMac + [
                ProcessorCache(level: 3, kind: .unified, sets: 32768, ways: 12, lineSize: 128)
            ])
        let l3 = try #require(withL3.structures.last { $0.type == 7 })
        #expect(l3.handle == 0x0703 && l3.string(at: 0x04) == "L3 Cache")
        #expect(l3.word(at: 0x05) == 0x0182)
        #expect(l3.word(at: 0x07) == 0x8300 && l3.word(at: 0x09) == 0x8300)
        #expect(l3.dword(at: 0x13) == 0x8000_0300 && l3.dword(at: 0x17) == 0x8000_0300)
        #expect(l3.bytes[0x12] == 0x09)
        #expect(withL3[4]?.word(at: 0x1E) == 0x0703)
        // 2047 MiB still fits the 16-bit sizes; above it only the 32-bit ones tell.
        for (ways, sets, size, wideSize) in [(2047, 8192, 0xFFF0, 0x8000_7FF0), (16, 1 << 20, 0xFFFF, 0x8000_8000)] {
            let large = try self.installed(
                caches: [
                    ProcessorCache(level: 2, kind: .unified, sets: UInt32(sets), ways: UInt32(ways), lineSize: 128)
                ])
            let cache = try #require(large[7])
            #expect(cache.word(at: 0x07) == UInt16(size) && cache.word(at: 0x09) == UInt16(size), "\(ways) ways")
            #expect(
                cache.dword(at: 0x13) == UInt32(wideSize) && cache.dword(at: 0x17) == UInt32(wideSize), "\(ways) ways")
        }
        let threeWays = try self.installed(
            caches: [ProcessorCache(level: 1, kind: .unified, sets: 64, ways: 3, lineSize: 64)])
        #expect(threeWays[7]?.bytes[0x12] == 0x01, "other")
        #expect(threeWays[7]?.string(at: 0x04) == "L1 Cache")
        #expect([0x1A, 0x1C, 0x1E].map { threeWays[4]?.word(at: $0) } == [0x0700, 0xFFFF, 0xFFFF])
    }

    @Test func describesTheMemory() throws {
        let installed = try installed()
        let array = try #require(installed[16])
        #expect(Array(array.bytes[0x04...0x06]) == [0x01, 0x03, 0x03], "other, system memory, no error correction")
        #expect(array.dword(at: 0x07) == 4 << 20)
        #expect(array.word(at: 0x0B) == 0xFFFE && array.word(at: 0x0D) == 1)
        #expect(array.qword(at: 0x0F) == 0)
        let device = try #require(installed[17])
        #expect(device.word(at: 0x04) == array.handle)
        #expect(device.word(at: 0x08) == 64 && device.word(at: 0x0A) == 64)
        #expect(device.word(at: 0x0C) == 4096)
        #expect(device.bytes[0x0E] == 0x01 && device.bytes[0x0F] == 0)
        #expect(device.string(at: 0x10) == "Memory")
        #expect(device.bytes[0x12] == 0x07, "RAM")
        #expect(device.dword(at: 0x1C) == 0)
        let mapped = try #require(installed[19])
        #expect(mapped.dword(at: 0x04) == 0x10_0000 && mapped.dword(at: 0x08) == 0x4F_FFFF)
        #expect(mapped.word(at: 0x0C) == array.handle && mapped.bytes[0x0E] == 1)
        #expect(mapped.qword(at: 0x0F) == 0 && mapped.qword(at: 0x17) == 0)

        // A size that is not a whole unit rounds up, so SMBIOS never gives less than the OS finds.
        let uneven = try self.installed(memorySize: (4 << 30) + (64 << 10))
        #expect(uneven[16]?.dword(at: 0x07) == 4_194_368)
        #expect(uneven[17]?.word(at: 0x0C) == 4097)
        #expect(uneven[19]?.dword(at: 0x08) == 0x50_003F)

        // Size holds up to 32 GiB - 2 MiB; from 32 GiB - 1 MiB, Extended Size does (7.18.5).
        let largest = try #require(try self.installed(memorySize: 32766 << 20)[17])
        #expect(largest.word(at: 0x0C) == 32766 && largest.dword(at: 0x1C) == 0)
        let extended = try #require(try self.installed(memorySize: 32767 << 20)[17])
        #expect(extended.word(at: 0x0C) == 0x7FFF && extended.dword(at: 0x1C) == 32767)
        let large = try #require(try self.installed(memorySize: 64 << 30)[17])
        #expect(large.word(at: 0x0C) == 0x7FFF && large.dword(at: 0x1C) == 65536)

        let huge = try self.installed(memorySize: 5 << 40)
        #expect(huge[16]?.dword(at: 0x07) == 0x8000_0000 && huge[16]?.qword(at: 0x0F) == 5 << 40)
        #expect(huge[19]?.dword(at: 0x04) == 0xFFFF_FFFF && huge[19]?.dword(at: 0x08) == 0xFFFF_FFFF)
        #expect(huge[19]?.qword(at: 0x0F) == 0x4000_0000 && huge[19]?.qword(at: 0x17) == 0x4000_0000 + (5 << 40) - 1)
    }

    @Test func endsWithBootStatus() throws {
        let installed = try installed()
        #expect(installed[32]?.bytes[0x0A] == 0, "no errors")
        #expect(installed[2]?.word(at: 0x0B) == installed[3]?.handle, "the board is in the chassis")
    }

    @Test func givesTheFilesQEMUsNames() throws {
        let id = try #require(VirtualMachineID(Self.example))
        let files = SMBIOSTables(spec: spec(id), processor: .standard, caches: []).files()
        #expect(Set(files.map(\.name)) == ["etc/smbios/smbios-tables", "etc/smbios/smbios-anchor"])
        #expect(files.allSatisfy { $0.written == nil }, "read-only")
    }

    // The identity is the identifier in config.json, so a bundle that moves keeps it, and a clone has its own. Both
    // keep the configuration's processor (ADR-0096).
    @Test func keepsTheIdentityWhereverTheBundleIs() throws {
        let configuration = MachineConfiguration(
            name: "windows", operatingSystem: .windows, cpuCount: 4, memorySize: 4 << 30, diskSize: 64 << 30,
            network: nil, account: GuestAccount(user: "osmates"), processor: Self.test)
        let library = URL(filePath: "/Users/someone/Library/Application Support/OSMates/Machines")
        let here = try tables(of: configuration, in: library)
        let there = try tables(of: configuration, in: URL(filePath: "/Volumes/Archive"))
        #expect(here.files().map(\.data) == there.files().map(\.data))

        var clone = configuration
        clone.id = VirtualMachineID()
        let cloned = try tables(of: clone, in: library)
        let system = try structure(1, in: here)
        let clonedSystem = try structure(1, in: cloned)
        #expect(system.bytes[0x08..<0x18] != clonedSystem.bytes[0x08..<0x18], "UUID")
        #expect(system.string(at: 0x07) == here.serialNumber)
        #expect(clonedSystem.string(at: 0x07) == cloned.serialNumber)
        #expect(here.serialNumber != cloned.serialNumber)
        for type: UInt8 in [1, 2, 3] {
            #expect(try structure(type, in: here).bytes != structure(type, in: cloned).bytes, "type \(type)")
        }
        let processor = try structure(4, in: cloned)
        #expect(processor.bytes == (try structure(4, in: here)).bytes)
        #expect(processor.string(at: 0x10) == "Test CPU 2468")
    }

    // As HypervisorMachine builds them: from the processor of the spec's firmware boot.
    private func tables(of configuration: MachineConfiguration, in library: URL) throws -> SMBIOSTables {
        let spec = configuration.spec(in: MachineBundle(library: library, id: configuration.id))
        guard case .firmware(let boot) = spec.boot, let processor = boot.processor else {
            throw VirtualMachineSpecError.noProcessor
        }
        return SMBIOSTables(spec: spec, processor: processor, caches: [])
    }

    private func structure(_ type: UInt8, in tables: SMBIOSTables) throws -> Installed.Structure {
        let file = try #require(tables.files().first { $0.name == SMBIOSTables.tablesFile })
        return try #require(try Installed([UInt8](file.data))[type])
    }
}
