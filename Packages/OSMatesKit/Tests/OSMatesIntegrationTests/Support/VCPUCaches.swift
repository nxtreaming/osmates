import Hypervisor

// The caches the engine describes to a guest, read with the engine's calls from Hypervisor.framework's vCPU
// configuration, which needs no VM (ADR-0076).
enum VCPUCaches {
    struct Cache: Equatable, CustomStringConvertible {
        var sets: Int
        var ways: Int
        var lineSize: Int

        var size: Int {
            sets * ways * lineSize
        }

        var kibibytes: Int {
            size >> 10
        }

        var description: String {
            "\(kibibytes) KiB, \(sets) sets of \(ways) ways of \(lineSize) bytes"
        }
    }

    struct Unexpected: Error, CustomStringConvertible {
        var description: String
    }

    // Separate level 1 caches and a unified level 2, as every Mac with Apple silicon reports them.
    static func current() throws -> (l1Data: Cache, l1Instruction: Cache, l2: Cache) {
        let configuration = hv_vcpu_config_create()
        var levels: UInt64 = 0
        var memoryModel: UInt64 = 0
        var data = [UInt64](repeating: 0, count: 8)
        var instruction = [UInt64](repeating: 0, count: 8)
        guard hv_vcpu_config_get_feature_reg(configuration, HV_FEATURE_REG_CLIDR_EL1, &levels) == HV_SUCCESS,
            hv_vcpu_config_get_feature_reg(configuration, HV_FEATURE_REG_ID_AA64MMFR2_EL1, &memoryModel)
                == HV_SUCCESS,
            hv_vcpu_config_get_ccsidr_el1_sys_reg_values(configuration, HV_CACHE_TYPE_DATA, &data) == HV_SUCCESS,
            hv_vcpu_config_get_ccsidr_el1_sys_reg_values(configuration, HV_CACHE_TYPE_INSTRUCTION, &instruction)
                == HV_SUCCESS
        else { throw Unexpected(description: "Hypervisor.framework's vCPU configuration cannot be read") }
        guard levels & 0b111_111 == 0b100_011, (levels >> 6) & 0b111 == 0 else {
            throw Unexpected(description: "CLIDR_EL1 is 0x\(String(levels, radix: 16))")
        }
        // ID_AA64MMFR2_EL1.CCIDX, bits 23:20, picks CCSIDR_EL1's 64-bit form.
        let wide = (memoryModel >> 20) & 0xF != 0
        func cache(_ value: UInt64) -> Cache {
            Cache(
                sets: Int((wide ? (value >> 32) & 0xFF_FFFF : (value >> 13) & 0x7FFF) + 1),
                ways: Int((wide ? (value >> 3) & 0x1F_FFFF : (value >> 3) & 0x3FF) + 1),
                lineSize: 1 << Int((value & 0b111) + 4))
        }
        return (cache(data[0]), cache(instruction[0]), cache(data[1]))
    }
}
