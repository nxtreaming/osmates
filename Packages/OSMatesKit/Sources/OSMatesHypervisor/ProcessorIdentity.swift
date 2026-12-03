import Hypervisor
import OSMatesDomain

// The processor a guest saw, which a restore on another Mac or after a macOS update has to give it again (ADR-0064).
struct ProcessorIdentity: Codable, Equatable, Sendable {
    var midr: UInt64
    // CTR_EL0, CLIDR_EL1 and DCZID_EL0, which Hypervisor.framework gives the guest as the host has them.
    var cacheType: UInt64
    var cacheLevels: UInt64
    var zeroBlock: UInt64
    // The ID_AA64 registers the guest read, by name.
    var features: [String: UInt64]

    struct FeatureRegister: Sendable {
        let name: String
        let register: hv_sys_reg_t
        let fields: [Field]

        // Fields of 4 bits unless `widths` gives another for the field at that bit; `signedFields`, by their lowest bit,
        // are the ones Arm's ID scheme makes signed (ARM DDI 0487, D19.1.3).
        init(
            name: String, register: hv_sys_reg_t, width: Int = 4, widths: [Int: Int] = [:],
            signedFields: Set<Int> = []
        ) {
            self.name = name
            self.register = register
            var fields: [Field] = []
            var shift = 0
            while shift < 64 {
                let width = widths[shift] ?? width
                fields.append(Field(shift: shift, width: width, isSigned: signedFields.contains(shift)))
                shift += width
            }
            self.fields = fields
        }
    }

    struct Field: Sendable {
        let shift: Int
        let width: Int
        let isSigned: Bool

        func bits(of value: UInt64) -> UInt64 {
            (value >> shift) & (1 << width - 1)
        }

        func level(in value: UInt64) -> Int {
            let bits = Int(bits(of: value))
            return isSigned && bits >= 1 << (width - 1) ? bits - (1 << width) : bits
        }

        var name: String {
            width == 1 ? "bit \(shift)" : "bits \(shift + width - 1):\(shift)"
        }
    }

    // The ID registers a vCPU reads and a restore writes back, in the order a saved state lists them; four of them only
    // where this Mac's Hypervisor.framework has them, from macOS 27 on (ADR-0096, ADR-0221).
    static func featureRegisters(on macOS: HostMacOS) -> [FeatureRegister] {
        let newer = macOS.has(.processorRegisters27) ? macOS27Registers() : [:]
        let registers: [FeatureRegister?] = [
            FeatureRegister(
                name: "ID_AA64PFR0_EL1", register: HV_SYS_REG_ID_AA64PFR0_EL1,
                signedFields: [16, 20]),
            FeatureRegister(
                name: "ID_AA64PFR1_EL1", register: HV_SYS_REG_ID_AA64PFR1_EL1),
            newer["ID_AA64PFR2_EL1"],
            FeatureRegister(
                name: "ID_AA64ZFR0_EL1", register: HV_SYS_REG_ID_AA64ZFR0_EL1),
            // A feature in each bit but four fields of 4 bits (Linux's arch/arm64/tools/sysreg).
            FeatureRegister(
                name: "ID_AA64SMFR0_EL1", register: HV_SYS_REG_ID_AA64SMFR0_EL1, width: 1,
                widths: [36: 4, 44: 4, 52: 4, 56: 4]),
            FeatureRegister(
                name: "ID_AA64DFR0_EL1", register: HV_SYS_REG_ID_AA64DFR0_EL1,
                signedFields: [36, 48]),
            // The breakpoint, watchpoint and context comparator counts and the system PMU's ID take 8 bits each.
            FeatureRegister(
                name: "ID_AA64DFR1_EL1", register: HV_SYS_REG_ID_AA64DFR1_EL1,
                widths: [0: 8, 8: 8, 16: 8, 24: 8, 56: 8]),
            FeatureRegister(
                name: "ID_AA64ISAR0_EL1", register: HV_SYS_REG_ID_AA64ISAR0_EL1),
            FeatureRegister(
                name: "ID_AA64ISAR1_EL1", register: HV_SYS_REG_ID_AA64ISAR1_EL1),
            newer["ID_AA64ISAR2_EL1"],
            FeatureRegister(
                name: "ID_AA64MMFR0_EL1", register: HV_SYS_REG_ID_AA64MMFR0_EL1,
                signedFields: [24, 28]),
            FeatureRegister(
                name: "ID_AA64MMFR1_EL1", register: HV_SYS_REG_ID_AA64MMFR1_EL1),
            FeatureRegister(
                name: "ID_AA64MMFR2_EL1", register: HV_SYS_REG_ID_AA64MMFR2_EL1),
            newer["ID_AA64MMFR3_EL1"],
            newer["ID_AA64MMFR4_EL1"],
        ]
        return registers.compactMap(\.self)
    }

    static let macOS27RegisterNames: Set<String> = [
        "ID_AA64PFR2_EL1", "ID_AA64ISAR2_EL1", "ID_AA64MMFR3_EL1", "ID_AA64MMFR4_EL1",
    ]

    private static func macOS27Registers() -> [String: FeatureRegister] {
        guard #available(macOS 27.0, *) else { return [:] }
        return [
            "ID_AA64PFR2_EL1": FeatureRegister(name: "ID_AA64PFR2_EL1", register: HV_SYS_REG_ID_AA64PFR2_EL1),
            "ID_AA64ISAR2_EL1": FeatureRegister(name: "ID_AA64ISAR2_EL1", register: HV_SYS_REG_ID_AA64ISAR2_EL1),
            "ID_AA64MMFR3_EL1": FeatureRegister(name: "ID_AA64MMFR3_EL1", register: HV_SYS_REG_ID_AA64MMFR3_EL1),
            "ID_AA64MMFR4_EL1": FeatureRegister(
                name: "ID_AA64MMFR4_EL1", register: HV_SYS_REG_ID_AA64MMFR4_EL1, signedFields: [24]),
        ]
    }

    // The engine sets it at creation to report a PMUv3, and does so again at a restore.
    static let setAtCreation = "ID_AA64DFR0_EL1"

    // This Mac's: the ID registers as a new vCPU of the machine reads them, before a restore writes them, and the cache
    // registers of Hypervisor.framework's vCPU configuration. The configuration's ID registers leave out what the
    // machine adds, such as its GIC in ID_AA64PFR0_EL1 (the state probe).
    static func host(midr: UInt64, features: [String: UInt64]) throws -> ProcessorIdentity {
        let configuration = hv_vcpu_config_create()
        func value(_ register: hv_feature_reg_t) throws -> UInt64 {
            var value: UInt64 = 0
            try check(hv_vcpu_config_get_feature_reg(configuration, register, &value), "hv_vcpu_config_get_feature_reg")
            return value
        }
        return ProcessorIdentity(
            midr: midr, cacheType: try value(HV_FEATURE_REG_CTR_EL0), cacheLevels: try value(HV_FEATURE_REG_CLIDR_EL1),
            zeroBlock: try value(HV_FEATURE_REG_DCZID_EL0), features: features)
    }

    // Why a guest that saw this processor cannot run on `host`: another model, a feature `host` lacks, or an ID register
    // this Mac's macOS does not write back.
    func problems(on host: ProcessorIdentity, macOS: HostMacOS) -> [String] {
        var problems: [String] = []
        for (name, saved, here) in [
            ("MIDR_EL1", midr, host.midr), ("CTR_EL0", cacheType, host.cacheType),
            ("CLIDR_EL1", cacheLevels, host.cacheLevels), ("DCZID_EL0", zeroBlock, host.zeroBlock),
        ] where saved != here {
            problems.append("\(name) is \(Self.hex(saved)) in the saved state and \(Self.hex(here)) here")
        }
        let registers = Self.featureRegisters(on: macOS)
        let unwritten = features.filter { name, value in
            value != 0 && Self.macOS27RegisterNames.contains(name) && !registers.contains { $0.name == name }
        }
        for name in unwritten.keys.sorted() {
            problems.append(
                "\(name) is \(Self.hex(features[name] ?? 0)) in the saved state, and only "
                    + "\(HostMacOS.needs(.processorRegisters27)) restores it")
        }
        for register in registers where register.name != Self.setAtCreation {
            guard let saved = features[register.name] else { continue }
            let here = host.features[register.name] ?? 0
            for field in register.fields where field.level(in: saved) > field.level(in: here) {
                problems.append(
                    "\(register.name) \(field.name) \(field.width == 1 ? "is" : "are") \(field.bits(of: saved)) in the "
                        + "saved state and \(field.bits(of: here)) here")
            }
        }
        return problems
    }

    static func hex(_ value: UInt64) -> String {
        "0x" + String(value, radix: 16)
    }
}
