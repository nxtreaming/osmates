import Hypervisor

// A cache of the vCPU as its own CLIDR_EL1 and CCSIDR_EL1 report it, which the PPTT and SMBIOS describe (ADR-0076).
// Level 1 is each vCPU's own; every higher level is one cache that all of them share.
struct ProcessorCache: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case data
        case instruction
        case unified
    }

    var level: Int
    var kind: Kind
    var sets: UInt32
    var ways: UInt32
    var lineSize: UInt16

    var size: UInt32 {
        sets * ways * UInt32(lineSize)
    }

    var isShared: Bool {
        level > 1
    }

    // CLIDR_EL1's Ctype fields from level 1 to the first without a cache, each level's CCSIDR_EL1 from `data` (data and
    // unified) or `instruction` by level from 1, in the 64-bit form with FEAT_CCIDX (ARM DDI 0487, D23.2). A cache whose
    // CCSIDR_EL1 is 0, or whose size passes 32 bits, is left out.
    static func decode(clidr: UInt64, ccidx: Bool, data: [UInt64], instruction: [UInt64]) -> [ProcessorCache] {
        var caches: [ProcessorCache] = []
        for level in 1...7 {
            let kinds: [Kind]
            switch (clidr >> (3 * (level - 1))) & 0b111 {
            case 1: kinds = [.instruction]
            case 2: kinds = [.data]
            case 3: kinds = [.instruction, .data]
            case 4: kinds = [.unified]
            default: return caches
            }
            for kind in kinds {
                let values = kind == .instruction ? instruction : data
                guard level <= values.count,
                    let cache = decode(values[level - 1], level: level, kind: kind, ccidx: ccidx)
                else { continue }
                caches.append(cache)
            }
        }
        return caches
    }

    private static func decode(_ ccsidr: UInt64, level: Int, kind: Kind, ccidx: Bool) -> ProcessorCache? {
        guard ccsidr != 0 else { return nil }
        let line = UInt64(1) << ((ccsidr & 0b111) + 4)
        let ways = (ccidx ? (ccsidr >> 3) & 0x1F_FFFF : (ccsidr >> 3) & 0x3FF) + 1
        let sets = (ccidx ? (ccsidr >> 32) & 0xFF_FFFF : (ccsidr >> 13) & 0x7FFF) + 1
        guard sets * ways * line <= UInt32.max else { return nil }
        return ProcessorCache(
            level: level, kind: kind, sets: UInt32(sets), ways: UInt32(ways), lineSize: UInt16(line))
    }

    // Hypervisor.framework's vCPU configuration, which gives the guest these registers; no VM needs to exist.
    static func hypervisor() throws -> [ProcessorCache] {
        let configuration = hv_vcpu_config_create()
        func feature(_ register: hv_feature_reg_t) throws -> UInt64 {
            var value: UInt64 = 0
            try check(hv_vcpu_config_get_feature_reg(configuration, register, &value), "hv_vcpu_config_get_feature_reg")
            return value
        }
        func values(_ type: hv_cache_type_t) throws -> [UInt64] {
            var values = [UInt64](repeating: 0, count: 8)
            try check(
                hv_vcpu_config_get_ccsidr_el1_sys_reg_values(configuration, type, &values),
                "hv_vcpu_config_get_ccsidr_el1_sys_reg_values")
            return values
        }
        // ID_AA64MMFR2_EL1.CCIDX, bits 23:20.
        let ccidx = (try feature(HV_FEATURE_REG_ID_AA64MMFR2_EL1) >> 20) & 0xF != 0
        return decode(
            clidr: try feature(HV_FEATURE_REG_CLIDR_EL1), ccidx: ccidx, data: try values(HV_CACHE_TYPE_DATA),
            instruction: try values(HV_CACHE_TYPE_INSTRUCTION))
    }
}
