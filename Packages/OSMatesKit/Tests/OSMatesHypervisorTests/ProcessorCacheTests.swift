import Testing

@testable import OSMatesHypervisor

@Suite struct ProcessorCacheTests {
    // What Hypervisor.framework's vCPU configuration reports on an M4 Pro, its efficiency cores' caches.
    static let thisMac = [
        ProcessorCache(level: 1, kind: .instruction, sets: 512, ways: 4, lineSize: 64),
        ProcessorCache(level: 1, kind: .data, sets: 128, ways: 8, lineSize: 64),
        ProcessorCache(level: 2, kind: .unified, sets: 2048, ways: 16, lineSize: 128),
    ]

    static func registers(_ values: [UInt64]) -> [UInt64] {
        values + [UInt64](repeating: 0, count: 8 - values.count)
    }

    // CLIDR_EL1 80000023h: separate level 1 caches and a unified level 2, in CCSIDR_EL1's 32-bit form.
    @Test func decodesThisMacsVCPUCaches() {
        let caches = ProcessorCache.decode(
            clidr: 0x8000_0023, ccidx: false, data: Self.registers([0x700F_E03A, 0x70FF_E07B]),
            instruction: Self.registers([0x203F_E01A]))
        #expect(caches == Self.thisMac)
        #expect(caches.map(\.size) == [131_072, 65_536, 4_194_304])
        #expect(caches.map(\.isShared) == [false, false, true])
    }

    // With FEAT_CCIDX the sets are at bits 55:32 and the ways at 23:3.
    @Test func decodesTheSixtyFourBitForm() {
        let ccsidr: UInt64 = 1023 << 32 | 15 << 3 | 2
        #expect(
            ProcessorCache.decode(clidr: 0x2, ccidx: true, data: Self.registers([ccsidr]), instruction: [])
                == [ProcessorCache(level: 1, kind: .data, sets: 1024, ways: 16, lineSize: 64)])
        #expect(
            ProcessorCache.decode(clidr: 0x2, ccidx: false, data: Self.registers([ccsidr]), instruction: [])
                == [ProcessorCache(level: 1, kind: .data, sets: 1, ways: 16, lineSize: 64)])
    }

    @Test func stopsAtTheFirstLevelWithoutACache() {
        let data = Self.registers([0x700F_E03A, 0x70FF_E07B, 0x70FF_E07B])
        let instruction = Self.registers([0x203F_E01A])
        // Level 3 unified after a level 2 without a cache.
        #expect(
            ProcessorCache.decode(clidr: 0x3 | 4 << 6, ccidx: false, data: data, instruction: instruction)
                == Array(Self.thisMac.prefix(2)))
        #expect(
            ProcessorCache.decode(clidr: 0x23, ccidx: false, data: data, instruction: Self.registers([]))
                == Array(Self.thisMac.dropFirst()))
        // 32,768 sets of 1,024 ways of 2 KiB lines pass 32 bits.
        let huge: UInt64 = 0x7FFF << 13 | 0x3FF << 3 | 7
        #expect(
            ProcessorCache.decode(clidr: 0x4, ccidx: false, data: Self.registers([huge]), instruction: []).isEmpty)
    }
}
