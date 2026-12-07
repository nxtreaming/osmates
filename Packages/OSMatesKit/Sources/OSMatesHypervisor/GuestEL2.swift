import Darwin
import Dispatch
import Hypervisor
import OSMatesApplication
import Synchronization

// What a machine with nested virtualization adds to the engine: Hypervisor.framework's EL2, where its vCPUs start, the
// GIC's hypervisor interface and maintenance interrupt, and PSCI through SMC (ADR-0205). A machine without it has none
// of this: its VM, its tables and its saved state are as they were.
struct GuestEL2: Equatable, Sendable {
    // The GIC's maintenance interrupt and the EL2 physical timer's, PPIs by their INTID.
    var maintenanceInterrupt: UInt32
    var physicalTimerInterrupt: UInt32

    static func host() throws -> GuestEL2 {
        func intid(_ interrupt: hv_gic_intid_t) throws -> UInt32 {
            var value: UInt32 = 0
            try check(hv_gic_get_intid(interrupt, &value), "hv_gic_get_intid")
            return value
        }
        return GuestEL2(
            maintenanceInterrupt: try intid(HV_GIC_INT_MAINTENANCE),
            physicalTimerInterrupt: try intid(HV_GIC_INT_EL2_PHYSICAL_TIMER))
    }

    // An HVC at EL2 is the guest hypervisor's own call, so PSCI comes through SMC, which no EL3 takes, as on QEMU's
    // virt machine with virtualization=on.
    static let psciMethod = "smc"

    // EL2h with every exception masked, as a reset leaves a core and the Arm boot protocol enters a kernel at EL2 (ARM
    // DDI 0487, SPSR_EL2.M[3:0] = 0b1001).
    static let startState: UInt64 = 0x3C9

    // PSTATE.M[3:2], the exception level, of a vCPU's CPSR.
    static func isAtEL2(cpsr: UInt64) -> Bool {
        cpsr & 0b1100 == 0b1000
    }

    // Apple's EL2 has no SME beside it, so a vCPU does not report it, as QEMU's hvf code does not.
    static let hiddenFeatures: [(register: hv_sys_reg_t, name: String, mask: UInt64)] = [
        (HV_SYS_REG_ID_AA64PFR1_EL1, "ID_AA64PFR1_EL1", 0xF << 24),
        (HV_SYS_REG_ID_AA64SMFR0_EL1, "ID_AA64SMFR0_EL1", .max),
    ]

    // Hypervisor.framework traps the guest's accesses to these and keeps their values for the vCPU, which QEMU's hvf
    // code reads and writes for the guest too; by the encoding of a trapped MRS or MSR (ARM DDI 0487, ESR_EL2.ISS for
    // EC 0x18).
    static let passedThrough: [UInt64: (register: hv_sys_reg_t, name: String)] = [
        encoding(op0: 3, op1: 4, crn: 14, crm: 1, op2: 0): (HV_SYS_REG_CNTHCTL_EL2, "CNTHCTL_EL2"),
        encoding(op0: 2, op1: 0, crn: 0, crm: 2, op2: 0): (HV_SYS_REG_MDCCINT_EL1, "MDCCINT_EL1"),
    ]

    static func encoding(op0: UInt64, op1: UInt64, crn: UInt64, crm: UInt64, op2: UInt64) -> UInt64 {
        op0 << 20 | op2 << 17 | op1 << 14 | crn << 10 | crm << 1
    }

    // A trapped access's register, without its Rt and direction.
    static func encoding(ofSyndrome syndrome: UInt64) -> UInt64 {
        syndrome & 0x3F_FC1E
    }

    // Every EL2 register of hv_sys_reg_t but CNTHP_TVAL_EL2, which is CNTHP_CVAL_EL2 seen from the count. A save keeps
    // them and a vCPU gets them back as created whenever it powers on; a restore writes HCR_EL2, which turns the
    // guest's stage 2 and traps on, last.
    static let registers: [(register: hv_sys_reg_t, name: String)] = [
        (HV_SYS_REG_CPTR_EL2, "CPTR_EL2"), (HV_SYS_REG_MDCR_EL2, "MDCR_EL2"), (HV_SYS_REG_VPIDR_EL2, "VPIDR_EL2"),
        (HV_SYS_REG_VMPIDR_EL2, "VMPIDR_EL2"), (HV_SYS_REG_VTCR_EL2, "VTCR_EL2"), (HV_SYS_REG_VTTBR_EL2, "VTTBR_EL2"),
        (HV_SYS_REG_TCR_EL2, "TCR_EL2"), (HV_SYS_REG_TTBR0_EL2, "TTBR0_EL2"), (HV_SYS_REG_TTBR1_EL2, "TTBR1_EL2"),
        (HV_SYS_REG_MAIR_EL2, "MAIR_EL2"), (HV_SYS_REG_VBAR_EL2, "VBAR_EL2"), (HV_SYS_REG_TPIDR_EL2, "TPIDR_EL2"),
        (HV_SYS_REG_SP_EL2, "SP_EL2"), (HV_SYS_REG_ELR_EL2, "ELR_EL2"), (HV_SYS_REG_SPSR_EL2, "SPSR_EL2"),
        (HV_SYS_REG_ESR_EL2, "ESR_EL2"), (HV_SYS_REG_FAR_EL2, "FAR_EL2"), (HV_SYS_REG_HPFAR_EL2, "HPFAR_EL2"),
        (HV_SYS_REG_CNTVOFF_EL2, "CNTVOFF_EL2"), (HV_SYS_REG_CNTHCTL_EL2, "CNTHCTL_EL2"),
        (HV_SYS_REG_CNTHP_CTL_EL2, "CNTHP_CTL_EL2"), (HV_SYS_REG_CNTHP_CVAL_EL2, "CNTHP_CVAL_EL2"),
        (HV_SYS_REG_SCTLR_EL2, "SCTLR_EL2"), (HV_SYS_REG_HCR_EL2, "HCR_EL2"),
    ]

    // The GIC's hypervisor interface: ICC_SRE_EL2, then the ICH registers in the order a restore writes them, with
    // ICH_HCR_EL2, which enables the virtual CPU interface, last. MISR, EISR and ELRSR follow from them, and VTR is the
    // GIC's own (ARM IHI 0069, 12.4).
    static func interfaceRegisters(listRegisters: Int) -> [InterfaceRegister] {
        let lists = (0..<min(listRegisters, 16)).map {
            InterfaceRegister.control(hv_gic_ich_reg_t(rawValue: HV_GIC_ICH_REG_LR0_EL2.rawValue + UInt16($0)))
        }
        return [.system(HV_GIC_ICC_REG_SRE_EL2), .control(HV_GIC_ICH_REG_VMCR_EL2)]
            + [.control(HV_GIC_ICH_REG_AP0R0_EL2), .control(HV_GIC_ICH_REG_AP1R0_EL2)] + lists
            + [.control(HV_GIC_ICH_REG_HCR_EL2)]
    }

    // ICH_VTR_EL2.ListRegs is one less than the list registers the GIC has.
    static func listRegisters(fromTypeRegister value: UInt64) -> Int {
        Int(value & 0x1F) + 1
    }

    enum InterfaceRegister: Equatable, Sendable {
        case system(hv_gic_icc_reg_t)
        case control(hv_gic_ich_reg_t)

        // Their encodings, which do not overlap.
        var id: UInt32 {
            switch self {
            case .system(let register): UInt32(register.rawValue)
            case .control(let register): UInt32(register.rawValue)
            }
        }

        // On the vCPU's own thread.
        func read(_ cpu: hv_vcpu_t) -> UInt64? {
            var value: UInt64 = 0
            let result =
                switch self {
                case .system(let register): hv_gic_get_icc_reg(cpu, register, &value)
                case .control(let register): hv_gic_get_ich_reg(cpu, register, &value)
                }
            return result == HV_SUCCESS ? value : nil
        }

        func write(_ value: UInt64, to cpu: hv_vcpu_t) throws {
            switch self {
            case .system(let register):
                try check(hv_gic_set_icc_reg(cpu, register, value), "hv_gic_set_icc_reg(\(id))")
            case .control(let register):
                try check(hv_gic_set_ich_reg(cpu, register, value), "hv_gic_set_ich_reg(\(id))")
            }
        }
    }
}

// What the VM is created with: the guest's address size, its stage 2 page and, for a machine with nested
// virtualization, EL2, which a Mac without it refuses before any VM exists (ADR-0205). The framework's default page is
// the Mac's, which a machine keeps without asking.
struct VirtualMachineConfiguration: Equatable {
    var addressBits: UInt32
    var nestedVirtualization: Bool
    var granule: IPAGranule = .sixteenKiB

    func make(
        support: (any NestedVirtualizationSupport)?,
        enableEL2: (hv_vm_config_t) -> hv_return_t = { hv_vm_config_set_el2_enabled($0, true) },
        setGranule: (hv_vm_config_t, hv_ipa_granule_t) -> hv_return_t = { hv_vm_config_set_ipa_granule($0, $1) }
    ) throws -> hv_vm_config_t {
        if nestedVirtualization, support?.isSupported != true {
            throw HypervisorError.nestedVirtualizationUnsupported
        }
        let configuration = hv_vm_config_create()
        try check(hv_vm_config_set_ipa_size(configuration, addressBits), "hv_vm_config_set_ipa_size")
        if granule != .sixteenKiB {
            try check(setGranule(configuration, granule.framework), "hv_vm_config_set_ipa_granule")
        }
        if nestedVirtualization {
            try check(enableEL2(configuration), "hv_vm_config_set_el2_enabled")
        }
        return configuration
    }
}

// Hypervisor.framework's GIC may never deliver the virtual timer's interrupt to a vCPU at EL2 (ADR-0205). A vCPU at EL2
// whose timer is due arms this before it enters the guest: `grace` after the deadline it is kicked out, and raises the
// interrupt itself when the GIC has it neither pending nor active. Each time is counted for the run's log.
final class LateTimerWatch: @unchecked Sendable {
    // `timer` and `armed` are the vCPU thread's; the counts are read at the vCPU's end.
    private let timer: DispatchSourceTimer
    private var armed: UInt64?
    let raised = Atomic(0)
    let reported = Atomic(0)

    // In ticks of the counter, which runs at 24 MHz on Apple silicon.
    static let grace = ticks(milliseconds: 2)
    static let recheck = ticks(milliseconds: 5)

    init(kick: @escaping @Sendable () -> Void) {
        timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "com.osmates.hypervisor.timer", qos: .userInitiated))
        timer.setEventHandler(handler: kick)
        timer.activate()
    }

    deinit {
        timer.cancel()
    }

    // Before the vCPU goes: no kick comes after it.
    func stop() {
        timer.cancel()
    }

    // When the vCPU checks again, by the host's counter: after the deadline and its grace, or a while from now once the
    // deadline is past. Nil for a timer that is not due to fire.
    static func nextCheck(deadline: UInt64?, now: UInt64) -> UInt64? {
        guard let deadline else { return nil }
        let due = deadline &+ grace
        return due > now ? due : now &+ recheck
    }

    // Whether a deadline is past its grace, when the vCPU raises the interrupt the GIC lacks.
    static func isLate(deadline: UInt64, now: UInt64) -> Bool {
        deadline &+ grace <= now
    }

    // At EL2 the timer counts the guest's physical count less the guest's own CNTVOFF_EL2.
    static func offset(framework: UInt64, guest: UInt64) -> UInt64 {
        framework &+ guest
    }

    // CNTV_CTL_EL0's ENABLE, IMASK and ISTATUS (ARM DDI 0487).
    static let enable: UInt64 = 1 << 0
    static let interruptMask: UInt64 = 1 << 1
    static let status: UInt64 = 1 << 2

    static func deadline(control: UInt64, compare: UInt64) -> UInt64? {
        control & (enable | interruptMask) == enable ? compare : nil
    }

    // ISTATUS as the timer shows it, which the framework leaves clear at EL2.
    static func control(_ control: UInt64, compare: UInt64, now: UInt64) -> UInt64 {
        compare <= now ? control | status : control & ~status
    }

    // On the vCPU's thread.
    func arm(at hostTime: UInt64?) {
        guard hostTime != armed else { return }
        armed = hostTime
        guard let hostTime else {
            timer.schedule(deadline: .distantFuture)
            return
        }
        let now = mach_absolute_time()
        let wait = hostTime > now ? Self.nanoseconds(ticks: hostTime - now) : 0
        timer.schedule(deadline: .now() + .nanoseconds(Int(clamping: wait)), leeway: .microseconds(200))
    }

    private static func ticks(milliseconds: UInt64) -> UInt64 {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return milliseconds * 1_000_000 * UInt64(timebase.denom) / UInt64(timebase.numer)
    }

    private static func nanoseconds(ticks: UInt64) -> UInt64 {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return ticks.multipliedReportingOverflow(by: UInt64(timebase.numer)).overflow
            ? .max : ticks * UInt64(timebase.numer) / UInt64(timebase.denom)
    }
}
