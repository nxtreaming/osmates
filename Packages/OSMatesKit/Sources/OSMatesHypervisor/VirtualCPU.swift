import Darwin
import Foundation
import Hypervisor
import os

// One vCPU on a thread of its own: Hypervisor.framework runs a vCPU only on the thread that created it.
final class VirtualCPU: @unchecked Sendable {
    // `create` sets `handle`, `exit` and `midr` on the vCPU's thread, which the machine waits for; the other state is
    // guarded by `condition`.
    let index: Int
    private(set) var handle: hv_vcpu_t = 0
    private var exit: UnsafeMutablePointer<hv_vcpu_exit_t>?
    private(set) var midr: UInt64 = 0
    // The machine holds its vCPUs, and the vCPU's thread holds the machine while it runs.
    private unowned let machine: MachineContext
    private let condition = NSCondition()
    private var start: (entry: UInt64, context: UInt64, generation: Int)?
    private var isOn = false
    // The machine's reset count when this vCPU last powered on; it runs until the machine resets again.
    private var generation = 0
    private var initialRegisters: [(hv_sys_reg_t, UInt64)] = []
    private var initialInterfaceRegisters: [(hv_gic_icc_reg_t, UInt64)] = []
    private var kicked = false
    private var timerInjected = false
    // The machine's frozen ticks this vCPU's counter has caught up with.
    private var frozenTicks: UInt64 = 0

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    init(index: Int, machine: MachineContext) {
        self.index = index
        self.machine = machine
    }

    var mpidr: UInt64 { 1 << 31 | Self.affinity(ofIndex: index) }

    // Aff0 numbers the CPUs, as in the device tree and the MADT.
    static func affinity(ofIndex index: Int) -> UInt64 { UInt64(index) }

    var isPoweredOn: Bool {
        condition.withLock { isOn }
    }

    // PSCI CPU_ON, or the firmware's start: false when the vCPU is already on. A start asked for before the
    // machine's last reset is dropped.
    func powerOn(entry: UInt64, context: UInt64, generation: Int) -> Bool {
        condition.withLock {
            guard !isOn, start == nil else { return false }
            start = (entry, context, generation)
            condition.broadcast()
            return true
        }
    }

    func wake() {
        condition.withLock {
            kicked = true
            condition.broadcast()
        }
    }

    // Creates the vCPU on the calling thread, which must then call `run`.
    func create() throws {
        try check(hv_vcpu_create(&handle, &exit, nil), "hv_vcpu_create")
        try check(hv_vcpu_set_sys_reg(handle, HV_SYS_REG_MPIDR_EL1, mpidr), "hv_vcpu_set_sys_reg")
        try check(hv_vcpu_get_sys_reg(handle, HV_SYS_REG_MIDR_EL1, &midr), "hv_vcpu_get_sys_reg")
        // A PMUv3, which Windows's boot manager reads; Hypervisor.framework emulates it once the vCPU reports one.
        var debugFeatures: UInt64 = 0
        try check(hv_vcpu_get_sys_reg(handle, HV_SYS_REG_ID_AA64DFR0_EL1, &debugFeatures), "hv_vcpu_get_sys_reg")
        try check(
            hv_vcpu_set_sys_reg(handle, HV_SYS_REG_ID_AA64DFR0_EL1, debugFeatures & ~(0xF << 8) | 1 << 8),
            "hv_vcpu_set_sys_reg")
        initialRegisters = Self.resetRegisters.compactMap { register in
            var value: UInt64 = 0
            return hv_vcpu_get_sys_reg(handle, register, &value) == HV_SUCCESS ? (register, value) : nil
        }
        initialInterfaceRegisters = Self.interfaceRegisters.compactMap { register in
            var value: UInt64 = 0
            return hv_gic_get_icc_reg(handle, register, &value) == HV_SUCCESS ? (register, value) : nil
        }
    }

    // The vCPU's GIC CPU interface, which hv_gic_reset leaves as it is. A CPU that a panic or a bugcheck stopped inside
    // an interrupt handler keeps that interrupt's active priority, which would hide every interrupt from the firmware.
    private static let interfaceRegisters: [hv_gic_icc_reg_t] = [
        HV_GIC_ICC_REG_PMR_EL1, HV_GIC_ICC_REG_BPR0_EL1, HV_GIC_ICC_REG_AP0R0_EL1, HV_GIC_ICC_REG_AP1R0_EL1,
        HV_GIC_ICC_REG_BPR1_EL1, HV_GIC_ICC_REG_CTLR_EL1, HV_GIC_ICC_REG_IGRPEN0_EL1, HV_GIC_ICC_REG_IGRPEN1_EL1,
    ]

    // The system registers the guest can change. A vCPU gets them back as they were when it was created whenever it
    // powers on, as PSCI's CPU_ON starts a core in its warm reset state.
    private static let resetRegisters: [hv_sys_reg_t] = [
        HV_SYS_REG_SCTLR_EL1, HV_SYS_REG_ACTLR_EL1, HV_SYS_REG_CPACR_EL1, HV_SYS_REG_TTBR0_EL1, HV_SYS_REG_TTBR1_EL1,
        HV_SYS_REG_TCR_EL1, HV_SYS_REG_SPSR_EL1, HV_SYS_REG_ELR_EL1, HV_SYS_REG_SP_EL0, HV_SYS_REG_SP_EL1,
        HV_SYS_REG_AFSR0_EL1, HV_SYS_REG_AFSR1_EL1, HV_SYS_REG_ESR_EL1, HV_SYS_REG_FAR_EL1, HV_SYS_REG_PAR_EL1,
        HV_SYS_REG_MAIR_EL1, HV_SYS_REG_AMAIR_EL1, HV_SYS_REG_VBAR_EL1, HV_SYS_REG_CONTEXTIDR_EL1, HV_SYS_REG_TPIDR_EL1,
        HV_SYS_REG_TPIDR_EL0, HV_SYS_REG_TPIDRRO_EL0, HV_SYS_REG_CNTKCTL_EL1, HV_SYS_REG_CSSELR_EL1,
        HV_SYS_REG_CNTV_CTL_EL0, HV_SYS_REG_CNTV_CVAL_EL0, HV_SYS_REG_CNTP_CTL_EL0, HV_SYS_REG_CNTP_CVAL_EL0,
        HV_SYS_REG_MDSCR_EL1, HV_SYS_REG_MDCCINT_EL1, HV_SYS_REG_APIAKEYLO_EL1, HV_SYS_REG_APIAKEYHI_EL1,
        HV_SYS_REG_APIBKEYLO_EL1, HV_SYS_REG_APIBKEYHI_EL1, HV_SYS_REG_APDAKEYLO_EL1, HV_SYS_REG_APDAKEYHI_EL1,
        HV_SYS_REG_APDBKEYLO_EL1, HV_SYS_REG_APDBKEYHI_EL1, HV_SYS_REG_APGAKEYLO_EL1, HV_SYS_REG_APGAKEYHI_EL1,
    ]

    private func restoreRegisters() throws {
        for (register, value) in initialRegisters {
            try check(hv_vcpu_set_sys_reg(handle, register, value), "hv_vcpu_set_sys_reg")
        }
        for (register, value) in initialInterfaceRegisters {
            try check(hv_gic_set_icc_reg(handle, register, value), "hv_gic_set_icc_reg")
        }
        for index in 0..<31 {
            try set(.x(index), 0)
        }
        for index in 0..<32 {
            let register = hv_simd_fp_reg_t(rawValue: HV_SIMD_FP_REG_Q0.rawValue + UInt32(index))
            try check(hv_vcpu_set_simd_fp_reg(handle, register, hv_simd_fp_uchar16_t()), "hv_vcpu_set_simd_fp_reg")
        }
        try check(hv_vcpu_set_reg(handle, HV_REG_FPCR, 0), "hv_vcpu_set_reg")
        try check(hv_vcpu_set_reg(handle, HV_REG_FPSR, 0), "hv_vcpu_set_reg")
    }

    func run() {
        defer { hv_vcpu_destroy(handle) }
        do {
            while let start = waitForPowerOn() {
                try restoreRegisters()
                try set(.pc, start.entry)
                try set(.x(0), start.context)
                // EL1 with SP_EL1, and every exception masked, as after a reset.
                try set(.cpsr, 0x3C5)
                try execute()
                powerOff()
            }
        } catch {
            machine.fail(String(describing: error))
        }
    }

    private func waitForPowerOn() -> (entry: UInt64, context: UInt64)? {
        condition.withLock {
            while !machine.isStopping {
                if let next = start {
                    start = nil
                    guard next.generation == machine.resets else { continue }
                    isOn = true
                    generation = next.generation
                    return (next.entry, next.context)
                }
                condition.wait()
            }
            return nil
        }
    }

    private func powerOff() {
        condition.withLock {
            isOn = false
            condition.broadcast()
        }
    }

    // Runs the vCPU until it powers off or the machine stops.
    private func execute() throws {
        guard let exit else { return }
        while !machine.isStopping, machine.resets == generation {
            // A pause waits for the guest's instructions and what they started in the devices to finish.
            guard let frozen = machine.enterGuest() else { return }
            defer { machine.leaveGuest() }
            try freezeCounter(until: frozen)
            try updateTimer()
            try check(hv_vcpu_run(handle), "hv_vcpu_run")
            switch exit.pointee.reason {
            case HV_EXIT_REASON_EXCEPTION:
                if try handle(exit.pointee.exception) == .poweredOff {
                    powerOff()
                    return
                }
            case HV_EXIT_REASON_VTIMER_ACTIVATED:
                try injectTimer()
            case HV_EXIT_REASON_CANCELED:
                continue
            default:
                throw HypervisorError.unhandledException(syndrome: 0, address: try get(.pc))
            }
        }
    }

    private enum Outcome {
        case resume
        case poweredOff
    }

    private func handle(_ exception: hv_vcpu_exit_exception_t) throws -> Outcome {
        let syndrome = exception.syndrome
        switch (syndrome >> 26) & 0x3F {
        case 0x24:
            try accessDevice(syndrome: syndrome, address: exception.physical_address)
            try advance()
        case 0x16:
            // The return address of an HVC is already the next instruction.
            return try callFirmware()
        case 0x17:
            try advance()
            return try callFirmware()
        case 0x01:
            if syndrome & 1 == 0 {
                try waitForInterrupt()
            }
            try advance()
        case 0x18:
            try accessSystemRegister(syndrome: syndrome)
            try advance()
        default:
            throw HypervisorError.unhandledException(syndrome: syndrome, address: try get(.pc))
        }
        return .resume
    }

    // MARK: - Devices

    // A data abort on a device register, decoded from its syndrome (ARM DDI 0487, ESR_EL2.ISS for data aborts).
    private func accessDevice(syndrome: UInt64, address: UInt64) throws {
        guard syndrome & (1 << 24) != 0 else {
            throw HypervisorError.unhandledException(syndrome: syndrome, address: address)
        }
        let width = 1 << Int((syndrome >> 22) & 3)
        let signExtends = syndrome & (1 << 21) != 0
        let register = Int((syndrome >> 16) & 0x1F)
        let isSixtyFourBit = syndrome & (1 << 15) != 0
        let isWrite = syndrome & (1 << 6) != 0
        let mask: UInt64 = width == 8 ? .max : (1 << (width * 8)) - 1
        let target = machine.bus.device(at: address)
        if isWrite {
            let value = register == 31 ? 0 : try get(.x(register)) & mask
            target?.device.write(value, at: target?.offset ?? 0, width: width)
            if target == nil { Self.logger.debug("Ignored a write to \(String(address, radix: 16), privacy: .public)") }
            return
        }
        var value = (target?.device.read(at: target?.offset ?? 0, width: width) ?? 0) & mask
        if signExtends, width < 8, value & (1 << (width * 8 - 1)) != 0 {
            value |= ~mask
        }
        if !isSixtyFourBit {
            value &= 0xFFFF_FFFF
        }
        if register != 31 {
            try set(.x(register), value)
        }
    }

    // A trapped MRS or MSR (ARM DDI 0487, ESR_EL2.ISS for EC 0x18): reads give 0 and writes are ignored.
    private func accessSystemRegister(syndrome: UInt64) throws {
        let isRead = syndrome & 1 != 0
        let register = Int((syndrome >> 5) & 0x1F)
        if isRead, register != 31 {
            try set(.x(register), 0)
        }
    }

    // MARK: - PSCI

    // PSCI 1.0 over HVC (ARM DEN 0022): the firmware's way to start vCPUs and to power the machine off.
    private func callFirmware() throws -> Outcome {
        let function = try get(.x(0)) & 0xFFFF_FFFF
        let notSupported = UInt64(bitPattern: -1)
        var result: UInt64 = 0
        var outcome = Outcome.resume
        switch function {
        case 0x8400_0000:
            result = 0x0001_0000
        case 0x8400_000A:
            let queried = try get(.x(1)) & 0xFFFF_FFFF
            result = Self.supported.contains(queried) ? 0 : notSupported
        case 0x8400_0001, 0xC400_0001:
            try waitForInterrupt()
        case 0x8400_0002:
            outcome = .poweredOff
        case 0x8400_0003, 0xC400_0003:
            let target = try get(.x(1)) & 0xFF_00FF_FFFF
            if let cpu = machine.cpu(withAffinity: target) {
                result =
                    cpu.powerOn(entry: try get(.x(2)), context: try get(.x(3)), generation: generation)
                    ? 0 : UInt64(bitPattern: -4)
            } else {
                result = UInt64(bitPattern: -2)
            }
        case 0x8400_0004, 0xC400_0004:
            let target = try get(.x(1)) & 0xFF_00FF_FFFF
            result = machine.cpu(withAffinity: target).map { $0.isPoweredOn ? 0 : 1 } ?? UInt64(bitPattern: -2)
        case 0x8400_0006:
            // No trusted OS needs migrating.
            result = 2
        case 0x8400_0008:
            machine.powerOff()
            outcome = .poweredOff
        case 0x8400_0009:
            machine.reset()
            outcome = .poweredOff
        default:
            result = notSupported
        }
        try set(.x(0), result)
        return outcome
    }

    private static let supported: Set<UInt64> = [
        0x8400_0000, 0x8400_0001, 0xC400_0001, 0x8400_0002, 0x8400_0003, 0xC400_0003, 0x8400_0004, 0xC400_0004,
        0x8400_0006, 0x8400_0008, 0x8400_0009, 0x8400_000A,
    ]

    // MARK: - Timer and waiting

    // The virtual timer's interrupt: Hypervisor.framework reports it once and masks it, and it is unmasked when
    // the timer no longer fires.
    private func injectTimer() throws {
        try check(
            hv_gic_set_redistributor_reg(handle, HV_GIC_REDISTRIBUTOR_REG_GICR_ISPENDR0, 1 << Self.timerInterrupt),
            "hv_gic_set_redistributor_reg")
        timerInjected = true
    }

    private func updateTimer() throws {
        guard timerInjected else { return }
        if let deadline = try timerDeadline(), deadline <= (try virtualCount()) { return }
        timerInjected = false
        try check(hv_vcpu_set_vtimer_mask(handle, false), "hv_vcpu_set_vtimer_mask")
    }

    // When the virtual timer fires next, in virtual counter ticks; nil when it is off or masked.
    private func timerDeadline() throws -> UInt64? {
        var control: UInt64 = 0
        var compare: UInt64 = 0
        try check(hv_vcpu_get_sys_reg(handle, HV_SYS_REG_CNTV_CTL_EL0, &control), "hv_vcpu_get_sys_reg")
        try check(hv_vcpu_get_sys_reg(handle, HV_SYS_REG_CNTV_CVAL_EL0, &compare), "hv_vcpu_get_sys_reg")
        return control & 0b11 == 0b01 ? compare : nil
    }

    // Hypervisor.framework sets the offset only on the vCPU's own thread (ADR-0046).
    private func freezeCounter(until frozen: UInt64) throws {
        guard frozen != frozenTicks else { return }
        var offset: UInt64 = 0
        try check(hv_vcpu_get_vtimer_offset(handle, &offset), "hv_vcpu_get_vtimer_offset")
        try check(hv_vcpu_set_vtimer_offset(handle, offset &+ (frozen &- frozenTicks)), "hv_vcpu_set_vtimer_offset")
        frozenTicks = frozen
    }

    private func virtualCount() throws -> UInt64 {
        var offset: UInt64 = 0
        try check(hv_vcpu_get_vtimer_offset(handle, &offset), "hv_vcpu_get_vtimer_offset")
        return mach_absolute_time() &- offset
    }

    // WFI: sleeps until the timer fires or a device wakes the vCPU.
    private func waitForInterrupt() throws {
        let now = try virtualCount()
        var wait = Self.longestWait
        if let deadline = try timerDeadline() {
            guard deadline > now else { return }
            wait = min(wait, Self.seconds(ticks: deadline - now))
        }
        condition.withLock {
            if !kicked, !machine.isStopping {
                _ = condition.wait(until: Date.now.addingTimeInterval(wait))
            }
            kicked = false
        }
    }

    private static let longestWait: TimeInterval = 0.1
    private static let timerInterrupt: UInt64 = 27

    private static func seconds(ticks: UInt64) -> TimeInterval {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }

    // MARK: - Registers

    private enum Register {
        case x(Int)
        case pc
        case cpsr

        var raw: hv_reg_t {
            switch self {
            case .x(let index): hv_reg_t(rawValue: HV_REG_X0.rawValue + UInt32(index))
            case .pc: HV_REG_PC
            case .cpsr: HV_REG_CPSR
            }
        }
    }

    private func get(_ register: Register) throws -> UInt64 {
        var value: UInt64 = 0
        try check(hv_vcpu_get_reg(handle, register.raw, &value), "hv_vcpu_get_reg")
        return value
    }

    private func set(_ register: Register, _ value: UInt64) throws {
        try check(hv_vcpu_set_reg(handle, register.raw, value), "hv_vcpu_set_reg")
    }

    private func advance() throws {
        try set(.pc, try get(.pc) + 4)
    }
}

// What a vCPU needs from the machine around it.
protocol MachineContext: AnyObject, Sendable {
    var bus: MMIOBus { get }
    var isStopping: Bool { get }
    // The ticks the guest's counter has stood still so far, nil when the machine is stopping.
    func enterGuest() -> UInt64?
    func leaveGuest()
    // How many times the machine has reset.
    var resets: Int { get }
    func cpu(withAffinity mpidr: UInt64) -> VirtualCPU?
    func powerOff()
    func reset()
    func fail(_ reason: String)
}
