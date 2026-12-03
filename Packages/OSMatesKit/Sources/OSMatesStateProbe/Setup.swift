import Darwin
import Foundation
import Hypervisor

@testable import OSMatesHypervisor

// What the probe puts in the machine before it saves: every register it can set to a value of its own, without
// breaking the guest's run, and a GIC with SPIs and SGIs enabled, pending, active and routed both ways.
struct Setup {
    let firstSPI: UInt32
    // Routed to vCPU 0, enabled and pending: vCPU 0 takes it after the restore.
    var pendingSPI: UInt32 { firstSPI + 9 }
    // Routed to vCPU 1, pending but disabled: it stays pending.
    var heldSPI: UInt32 { firstSPI + 10 }
    // Active and never ended.
    var activeSPI: UInt32 { firstSPI + 8 }
    // vCPU 1 takes this SGI after the restore; vCPU 0 keeps SGI 5 pending, as it is disabled there.
    static let pendingSGI: UInt32 = 3
    static let heldSGI: UInt32 = 5
    static let activeSGI: UInt32 = 7
    static let timerInterrupt: UInt32 = 27
    static let physicalTimerInterrupt: UInt32 = 30
    // The guest unmasks interrupts 1 s of guest time after it starts. Its virtual timers fire after 2 and 2.5 s, its
    // physical timers after 3 and 3.5 s, both counted on the virtual counter, which the physical one reads as.
    static let unmaskAfter: Double = 1
    static let timerAfter: [Double] = [2, 2.5]
    static let physicalTimerAfter: [Double] = [3, 3.5]

    static func ticks(_ seconds: Double) -> UInt64 {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return UInt64(seconds * 1e9 * Double(timebase.denom) / Double(timebase.numer))
    }

    // The guest's code and vectors, and a pattern of pages with data and pages of zeros for the memory image.
    static func writeMemory(_ ram: GuestMemory) {
        for (index, word) in GuestProgram.instructions.enumerated() {
            ram.store(word, at: GuestProgram.code + UInt64(index * 4))
        }
        for (index, word) in GuestProgram.vectorTable.enumerated() {
            ram.store(word, at: GuestProgram.vectors + UInt64(index * 4))
        }
        for page in patternPages {
            for word in stride(from: 0, to: MemoryImage.page, by: 8) {
                let address = MemoryMap.ram + UInt64(page * MemoryImage.page + word)
                ram.store(patternWord(at: address), at: address)
            }
        }
    }

    // Every third page from 1 MiB to 9 MiB, and the last page.
    static var patternPages: [Int] {
        let pages = Int(ProbeMachine.memorySize) / MemoryImage.page
        return Array(stride(from: 64, to: 576, by: 3)) + [pages - 1]
    }

    static func patternWord(at address: UInt64) -> UInt64 {
        address &* 0x9E37_79B9_7F4A_7C15 | 1
    }

    // Neither writeMemory, the guest nor a restore's 1 MiB blocks reach these bytes (ADR-0097).
    static var untouched: Range<Int> {
        9 << 20..<Int(ProbeMachine.memorySize) - (1 << 20)
    }

    static func touchedCount(of ram: GuestMemory) -> Int {
        MemoryImage.touchedPages(of: ram, in: untouched).filter { $0 }.count
    }

    // Whether memory holds the code, the pattern and zeros everywhere else.
    static func memoryMatches(_ ram: GuestMemory) -> Bool {
        var expected = Data(count: Int(ram.size))
        return expected.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return false }
            writeMemory(GuestMemory(base: MemoryMap.ram, size: ram.size, pointer: base))
            return memcmp(base, ram.pointer, bytes.count) == 0
        }
    }

    // On the vCPU's thread, once it holds at the gate after its firmware start. Returns the system registers that
    // refused a value, which keep the one they had.
    static func setRegisters(of cpu: VirtualCPU) throws -> [String] {
        let handle = cpu.handle
        let index = UInt64(cpu.index)
        var refused: [String] = []
        func system(_ register: hv_sys_reg_t, _ value: UInt64) {
            guard cpu.acceptedRegisters.contains(register) else { return }
            let result = hv_vcpu_set_sys_reg(handle, register, value)
            if result != HV_SUCCESS {
                refused.append(
                    "vCPU \(index) \(VirtualCPU.name(of: register)) = \(ProcessorIdentity.hex(value)): "
                        + String(UInt32(bitPattern: result), radix: 16))
            }
        }
        func read(_ register: hv_sys_reg_t) throws -> UInt64 {
            var value: UInt64 = 0
            try check(hv_vcpu_get_sys_reg(handle, register, &value), "hv_vcpu_get_sys_reg")
            return value
        }
        for (number, (register, _)) in VirtualCPU.savedRegisters.enumerated() {
            system(register, 0x5A00_0000_0000_0000 | index << 48 | UInt64(number) << 16 | 0x40)
        }
        for number in 0..<16 {
            let base = 0x8000 + UInt16(number * 8)
            system(hv_sys_reg_t(rawValue: base + 4), 0x4000_1000 + UInt64(number) * 0x40)
            // Enabled bits clear, so that no breakpoint or watchpoint fires.
            system(hv_sys_reg_t(rawValue: base + 5), 0x1E6)
            system(hv_sys_reg_t(rawValue: base + 6), 0x4000_2000 + UInt64(number) * 0x40)
            system(hv_sys_reg_t(rawValue: base + 7), 0x1FFE)
        }
        system(HV_SYS_REG_MDSCR_EL1, 1 << 12)
        system(HV_SYS_REG_MDCCINT_EL1, 0)
        system(HV_SYS_REG_SCTLR_EL1, try read(HV_SYS_REG_SCTLR_EL1) & ~1 | 1 << 26 | 1 << 15)
        system(HV_SYS_REG_CPACR_EL1, 0x0333_0000)
        system(HV_SYS_REG_ACTLR_EL1, 1 << 1)
        system(HV_SYS_REG_VBAR_EL1, GuestProgram.vectors)
        system(HV_SYS_REG_CSSELR_EL1, 2)
        system(HV_SYS_REG_CNTKCTL_EL1, 0x3)
        system(HV_SYS_REG_SMPRI_EL1, 5)
        if let length = VirtualCPU.streamingVectorLength {
            system(HV_SYS_REG_SMCR_EL1, UInt64(length / 16 - 1) | 1 << 30)
        }
        var offset: UInt64 = 0
        try check(hv_vcpu_get_vtimer_offset(handle, &offset), "hv_vcpu_get_vtimer_offset")
        let virtualNow = mach_absolute_time() &- offset
        system(HV_SYS_REG_CNTV_CVAL_EL0, virtualNow + ticks(timerAfter[cpu.index]))
        system(HV_SYS_REG_CNTV_CTL_EL0, 1)
        system(HV_SYS_REG_CNTP_CVAL_EL0, virtualNow + ticks(physicalTimerAfter[cpu.index]))
        system(HV_SYS_REG_CNTP_CTL_EL0, 1)

        // vCPU 0 streams with its array on; vCPU 1 has the array on without streaming.
        var isStreaming = false
        if let length = VirtualCPU.streamingVectorLength {
            isStreaming = cpu.index == 0
            var state = hv_vcpu_sme_state_t(streaming_sve_mode_enabled: isStreaming, za_storage_enabled: true)
            try check(hv_vcpu_set_sme_state(handle, &state), "hv_vcpu_set_sme_state")
            if isStreaming {
                for number in 0..<32 {
                    let bytes = pattern(count: length, seed: index << 8 | UInt64(number))
                    try check(
                        hv_vcpu_set_sme_z_reg(
                            handle, hv_sme_z_reg_t(rawValue: HV_SME_Z_REG_0.rawValue + UInt32(number)), bytes, length),
                        "hv_vcpu_set_sme_z_reg")
                }
                for number in 0..<16 {
                    let bytes = pattern(count: length / 8, seed: 0x100 | index << 8 | UInt64(number))
                    try check(
                        hv_vcpu_set_sme_p_reg(
                            handle, hv_sme_p_reg_t(rawValue: HV_SME_P_REG_0.rawValue + UInt32(number)), bytes,
                            length / 8),
                        "hv_vcpu_set_sme_p_reg")
                }
            }
            let array = pattern(count: length * length, seed: 0x200 | index)
            try check(hv_vcpu_set_sme_za_reg(handle, array, array.count), "hv_vcpu_set_sme_za_reg")
            var table = hv_sme_zt0_uchar64_t()
            for byte in 0..<64 {
                table[byte] = UInt8(truncatingIfNeeded: 0x30 + byte * 3 + Int(index))
            }
            try check(hv_vcpu_set_sme_zt0_reg(handle, &table), "hv_vcpu_set_sme_zt0_reg")
        }
        if !isStreaming {
            for number in 0..<32 {
                var value = hv_simd_fp_uchar16_t()
                for byte in 0..<16 {
                    value[byte] = UInt8(truncatingIfNeeded: number * 16 + byte + Int(index) * 7)
                }
                try check(
                    hv_vcpu_set_simd_fp_reg(
                        handle, hv_simd_fp_reg_t(rawValue: HV_SIMD_FP_REG_Q0.rawValue + UInt32(number)), value),
                    "hv_vcpu_set_simd_fp_reg")
            }
        }
        for number in 0..<31 {
            try check(
                hv_vcpu_set_reg(
                    handle, hv_reg_t(rawValue: HV_REG_X0.rawValue + UInt32(number)),
                    0xA5A5_0000_0000_0000 | index << 40 | UInt64(number)),
                "hv_vcpu_set_reg")
        }
        try check(
            hv_vcpu_set_reg(handle, HV_REG_X10, GuestProgram.device + index * GuestProgram.slotSize), "hv_vcpu_set_reg")
        try check(hv_vcpu_set_reg(handle, HV_REG_X12, virtualNow + ticks(unmaskAfter)), "hv_vcpu_set_reg")
        try check(hv_vcpu_set_reg(handle, HV_REG_PC, GuestProgram.code), "hv_vcpu_set_reg")
        try check(hv_vcpu_set_reg(handle, HV_REG_CPSR, 0x3C5), "hv_vcpu_set_reg")
        try check(hv_vcpu_set_reg(handle, HV_REG_FPCR, 0x0340_0000), "hv_vcpu_set_reg")
        try check(hv_vcpu_set_reg(handle, HV_REG_FPSR, 0x0800_009F), "hv_vcpu_set_reg")
        // Masked by CPSR.A, so it stays pending; Hypervisor.framework sets it from macOS 27 on (ADR-0221).
        if #available(macOS 27.0, *) {
            try check(hv_vcpu_set_serror(handle, cpu.index == 1), "hv_vcpu_set_serror")
        }

        try setRedistributor(of: cpu)
        try setInterface(of: cpu)
        return refused
    }

    private static func setRedistributor(of cpu: VirtualCPU) throws {
        func write(_ register: hv_gic_redistributor_reg_t, _ value: UInt64) throws {
            try check(hv_gic_set_redistributor_reg(cpu.handle, register, value), "hv_gic_set_redistributor_reg")
        }
        try write(HV_GIC_REDISTRIBUTOR_REG_GICR_IGROUPR0, 0xFFFF_FFFF)
        for number in 0..<8 {
            let priorities = (0..<4).reduce(UInt64(0)) { value, byte in
                let interrupt = UInt32(number * 4 + byte)
                let priority: UInt64 =
                    [timerInterrupt, physicalTimerInterrupt, pendingSGI].contains(interrupt)
                    ? 0x80 : 0xA0 + UInt64(interrupt % 4) * 8
                return value | priority << (byte * 8)
            }
            try write(
                hv_gic_redistributor_reg_t(
                    rawValue: HV_GIC_REDISTRIBUTOR_REG_GICR_IPRIORITYR0.rawValue + UInt32(number * 4)),
                priorities)
        }
        let enabled: UInt64 = cpu.index == 1 ? 1 << pendingSGI | 1 << 1 : 1 << 1 | 1 << 2
        try write(
            HV_GIC_REDISTRIBUTOR_REG_GICR_ISENABLER0, enabled | 1 << timerInterrupt | 1 << physicalTimerInterrupt)
        try write(HV_GIC_REDISTRIBUTOR_REG_GICR_ISPENDR0, cpu.index == 1 ? 1 << pendingSGI : 1 << heldSGI)
        if cpu.index == 0 {
            try write(HV_GIC_REDISTRIBUTOR_REG_GICR_ISACTIVER0, 1 << activeSGI)
        }
    }

    // vCPU 0 runs at an active priority of 0xC0, above which the pending SPI and the timer still preempt.
    private static func setInterface(of cpu: VirtualCPU) throws {
        func write(_ register: hv_gic_icc_reg_t, _ value: UInt64) throws {
            try check(hv_gic_set_icc_reg(cpu.handle, register, value), "hv_gic_set_icc_reg(\(register.rawValue))")
        }
        try write(HV_GIC_ICC_REG_PMR_EL1, 0xF0)
        try write(HV_GIC_ICC_REG_BPR0_EL1, cpu.index == 0 ? 1 : 2)
        try write(HV_GIC_ICC_REG_BPR1_EL1, cpu.index == 0 ? 2 : 3)
        try write(HV_GIC_ICC_REG_IGRPEN1_EL1, 1)
        if cpu.index == 0 {
            try write(HV_GIC_ICC_REG_AP1R0_EL1, 1 << (0xC0 >> 3))
        }
    }

    // From any thread, after each vCPU set its redistributor.
    func setDistributor(_ layout: InterruptController.Layout) throws {
        func read(_ offset: UInt32) throws -> UInt64 {
            var value: UInt64 = 0
            try check(
                hv_gic_get_distributor_reg(hv_gic_distributor_reg_t(rawValue: UInt16(offset)), &value),
                "hv_gic_get_distributor_reg")
            return value
        }
        func write(_ offset: UInt32, _ value: UInt64) throws {
            try check(
                hv_gic_set_distributor_reg(hv_gic_distributor_reg_t(rawValue: UInt16(offset)), value),
                "hv_gic_set_distributor_reg(\(String(offset, radix: 16)))")
        }
        func bit(_ interrupt: UInt32, at base: UInt32) throws {
            let offset = base + interrupt / 32 * 4
            try write(offset, try read(offset) | 1 << (interrupt % 32))
        }
        try write(0x0000, try read(0x0000) | 0b11)
        for number in layout.registers(holding: 32) {
            try write(0x0080 + number * 4, 0xFFFF_FFFF)
        }
        for number in layout.registers(holding: 4) {
            let priorities = (0..<4).reduce(UInt64(0)) { value, byte in
                let interrupt = number * 4 + UInt32(byte)
                let priority: UInt64 = interrupt == pendingSPI ? 0x80 : 0x88 + UInt64(interrupt % 8) * 8
                return value | priority << (byte * 8)
            }
            try write(0x0400 + number * 4, priorities)
        }
        // SPIs 40 to 47 from the first are edge-triggered.
        let edges = (firstSPI + 8) / 16
        try write(0x0C00 + edges * 4, 0xAAAA_0000)
        for interrupt in layout.registers(holding: 1) {
            let target: UInt64 = interrupt == pendingSPI || interrupt == activeSPI ? 0 : interrupt % 2 == 0 ? 0 : 1
            try write(0x6000 + interrupt * 8, target)
        }
        for interrupt in [activeSPI, pendingSPI, firstSPI + 11, firstSPI + 12] {
            try bit(interrupt, at: 0x0100)
        }
        try bit(pendingSPI, at: 0x0200)
        try bit(heldSPI, at: 0x0200)
        try bit(activeSPI, at: 0x0300)
    }

    static func pattern(count: Int, seed: UInt64) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: (UInt64($0) &* 0x9E37_79B9 &+ seed &* 0x45) >> 3) }
    }
}
