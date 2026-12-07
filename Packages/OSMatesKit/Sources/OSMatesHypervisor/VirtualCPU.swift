import Darwin
import Foundation
import Hypervisor
import OSMatesDomain
import Synchronization
import os

// One vCPU on a thread of its own: Hypervisor.framework runs a vCPU only on the thread that created it.
final class VirtualCPU: @unchecked Sendable {
    // `create` sets `handle`, `exit`, `midr`, the MIDR_EL1 the guest reads, and what the framework accepts on the
    // vCPU's thread, which the machine waits for; `condition` guards the power state and the mail, `activity` its own
    // record, and the rest is the vCPU thread's own.
    let index: Int
    private(set) var handle: hv_vcpu_t = 0
    private var exit: UnsafeMutablePointer<hv_vcpu_exit_t>?
    private(set) var midr: UInt64 = 0
    // The machine's MIDR_EL1; nil keeps the framework's (ADR-0096).
    private let processorID: UInt32?
    // The vCPU starts at EL2, in a VM created with it (ADR-0205).
    let hasEL2: Bool
    // This Mac's, which decides the calls of macOS 27 the vCPU makes (ADR-0221).
    let macOS: HostMacOS
    // The machine holds its vCPUs, and the vCPU's thread holds the machine while it runs.
    private unowned let machine: MachineContext
    private let condition = NSCondition()
    private var start: (kind: Start, generation: Int)?
    private var isOn = false
    // The machine's reset count when this vCPU last powered on; it runs until the machine resets again.
    private var generation = 0
    private var initialRegisters: [(hv_sys_reg_t, UInt64)] = []
    private var initialInterfaceRegisters: [(hv_gic_icc_reg_t, UInt64)] = []
    private var initialHypervisorInterface: [(GuestEL2.InterfaceRegister, UInt64)] = []
    // The system registers of `savedRegisters`, and with EL2 of `GuestEL2.registers`, that Hypervisor.framework reads
    // and writes for this vCPU.
    private(set) var acceptedRegisters: [hv_sys_reg_t] = []
    // With EL2, the registers of the GIC's hypervisor interface it reads and writes.
    private(set) var acceptedHypervisorInterface: [GuestEL2.InterfaceRegister] = []
    private var lateTimer: LateTimerWatch?
    private var loggedHypervisorCall = false
    private var kicked = false
    private var timerInjected = false
    // The machine's counter offset this vCPU's vtimer has caught up with.
    private var counterOffset: UInt64 = 0
    // Work for this thread, which alone may touch the vCPU's registers.
    private var mail: [Letter] = []
    private var isMailClosed = false
    // The activity meter asks; the vCPU reads its count at its next exit (ADR-0076).
    private let sampleRequested = Atomic(false)
    private let activity = Mutex(ActivityRecord())
    // Nil where Hypervisor.framework does not count the time at WFI (ADR-0076, ADR-0221).
    private let readWaitTime: WaitTimeReader?

    typealias WaitTimeReader = @Sendable (hv_vcpu_t, UnsafeMutablePointer<UInt64>) -> hv_return_t

    enum Start: Equatable {
        // At the firmware's entry or a CPU_ON's, in the warm reset state.
        case firmware(entry: UInt64, context: UInt64)
        // Where a restored vCPU was, with its registers as they were (ADR-0064).
        case resume
    }

    private struct Letter {
        // False when the thread ended before it could run it.
        let deliver: @Sendable (Bool) -> Void
    }

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    // Without `readWaitTime`, the one of `macOS`.
    init(
        index: Int, processorID: UInt32?, machine: MachineContext, hasEL2: Bool = false, macOS: HostMacOS,
        readWaitTime: WaitTimeReader? = nil
    ) {
        self.index = index
        self.processorID = processorID
        self.hasEL2 = hasEL2
        self.machine = machine
        self.macOS = macOS
        self.readWaitTime = readWaitTime ?? Self.waitTimeReader(on: macOS)
    }

    // With the in-kernel GIC, the framework waits at WFI inside hv_vcpu_run, so only its count tells the time.
    static func waitTimeReader(on macOS: HostMacOS) -> WaitTimeReader? {
        guard macOS.has(.guestWaitTime), #available(macOS 27.0, *) else { return nil }
        return { hv_vcpu_get_wait_for_interrupt_time($0, $1) }
    }

    // Whether the activity meter gets the guest's share of time from this vCPU.
    var readsWaitTime: Bool { readWaitTime != nil }

    var mpidr: UInt64 { 1 << 31 | Self.affinity(ofIndex: index) }

    // 16 CPUs to each Aff1 value, as KVM and QEMU give them: a GICv3 SGI names its targets among 16 Aff0 values.
    static func affinity(ofIndex index: Int) -> UInt64 { UInt64(index / 16) << 8 | UInt64(index % 16) }

    var isPoweredOn: Bool {
        condition.withLock { isOn }
    }

    // PSCI CPU_ON, or the firmware's start: false when the vCPU is already on. A start asked for before the
    // machine's last reset is dropped.
    func powerOn(entry: UInt64, context: UInt64, generation: Int) -> Bool {
        condition.withLock {
            guard !isOn, start == nil else { return false }
            start = (.firmware(entry: entry, context: context), generation)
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

    // Out of the guest, and out of a WFI's wait.
    static func kick(_ cpus: [VirtualCPU]) {
        for cpu in cpus {
            cpu.wake()
        }
        var handles = cpus.map(\.handle)
        hv_vcpus_exit(&handles, UInt32(handles.count))
    }

    // Creates the vCPU on the calling thread, which must then call `run`.
    func create() throws {
        try check(hv_vcpu_create(&handle, &exit, nil), "hv_vcpu_create")
        try check(hv_vcpu_set_sys_reg(handle, HV_SYS_REG_MPIDR_EL1, mpidr), "hv_vcpu_set_sys_reg")
        try check(hv_vcpu_get_sys_reg(handle, HV_SYS_REG_MIDR_EL1, &midr), "hv_vcpu_get_sys_reg")
        if let processorID {
            let given = midr
            // The machine's MIDR_EL1 where the framework takes it; the machine runs with the Mac's where it does not.
            let result = hv_vcpu_set_sys_reg(handle, HV_SYS_REG_MIDR_EL1, UInt64(processorID))
            try check(hv_vcpu_get_sys_reg(handle, HV_SYS_REG_MIDR_EL1, &midr), "hv_vcpu_get_sys_reg")
            if index == 0,
                let note = Self.processorIDNote(given: given, wanted: processorID, result: result, readBack: midr)
            {
                Self.logger.log(level: note.type, "\(note.message, privacy: .public)")
            }
        }
        // A PMUv3, which Windows's boot manager reads; Hypervisor.framework emulates it once the vCPU reports one.
        var debugFeatures: UInt64 = 0
        try check(hv_vcpu_get_sys_reg(handle, HV_SYS_REG_ID_AA64DFR0_EL1, &debugFeatures), "hv_vcpu_get_sys_reg")
        try check(
            hv_vcpu_set_sys_reg(handle, HV_SYS_REG_ID_AA64DFR0_EL1, debugFeatures & ~(0xF << 8) | 1 << 8),
            "hv_vcpu_set_sys_reg")
        let hypervisorRegisters = hasEL2 ? GuestEL2.registers.map(\.register) : []
        initialRegisters = (Self.resetRegisters + hypervisorRegisters).compactMap { register in
            var value: UInt64 = 0
            return hv_vcpu_get_sys_reg(handle, register, &value) == HV_SUCCESS ? (register, value) : nil
        }
        initialInterfaceRegisters = Self.interfaceRegisters.compactMap { register in
            var value: UInt64 = 0
            return hv_gic_get_icc_reg(handle, register, &value) == HV_SUCCESS ? (register, value) : nil
        }
        acceptedRegisters = (Self.savedRegisters.map(\.register) + hypervisorRegisters).filter { register in
            var value: UInt64 = 0
            return hv_vcpu_get_sys_reg(handle, register, &value) == HV_SUCCESS
                && hv_vcpu_set_sys_reg(handle, register, value) == HV_SUCCESS
        }
        if hasEL2 {
            try createEL2()
        }
    }

    // The ID registers without SME, the GIC's hypervisor interface as created, and the watch on the virtual timer
    // (ADR-0205).
    private func createEL2() throws {
        for hidden in GuestEL2.hiddenFeatures {
            var value: UInt64 = 0
            guard hv_vcpu_get_sys_reg(handle, hidden.register, &value) == HV_SUCCESS, value & hidden.mask != 0 else {
                continue
            }
            let result = hv_vcpu_set_sys_reg(handle, hidden.register, value & ~hidden.mask)
            if result != HV_SUCCESS, index == 0 {
                Self.logger.error(
                    "Hypervisor.framework keeps \(hidden.name, privacy: .public) at \(ProcessorIdentity.hex(value), privacy: .public) beside EL2 (\(String(UInt32(bitPattern: result), radix: 16), privacy: .public))"
                )
            }
        }
        // Without it the guest has no virtual CPU interface to drive, which the run's log shows.
        var typeRegister: UInt64 = 0
        let typeResult = hv_gic_get_ich_reg(handle, HV_GIC_ICH_REG_VTR_EL2, &typeRegister)
        if typeResult != HV_SUCCESS {
            Self.logger.error(
                "vCPU \(self.index) cannot read ICH_VTR_EL2 (\(String(UInt32(bitPattern: typeResult), radix: 16), privacy: .public))"
            )
        }
        let interface =
            typeResult == HV_SUCCESS
            ? GuestEL2.interfaceRegisters(listRegisters: GuestEL2.listRegisters(fromTypeRegister: typeRegister)) : []
        initialHypervisorInterface = interface.compactMap { register in register.read(handle).map { (register, $0) } }
        acceptedHypervisorInterface = initialHypervisorInterface.compactMap { register, value in
            (try? register.write(value, to: handle)) == nil ? nil : register
        }
        var memoryFeatures: UInt64 = 0
        if index == 0, hv_vcpu_get_sys_reg(handle, HV_SYS_REG_ID_AA64MMFR1_EL1, &memoryFeatures) == HV_SUCCESS {
            Self.logger.notice(
                "EL2 for the guest: ID_AA64MMFR1_EL1.VH \((memoryFeatures >> 8) & 0xF), ICH_VTR_EL2 \(ProcessorIdentity.hex(typeRegister), privacy: .public), \(self.acceptedRegisters.count) system registers saved"
            )
        }
        let cpu = handle
        lateTimer = LateTimerWatch {
            var handles = [cpu]
            hv_vcpus_exit(&handles, 1)
        }
    }

    // MARK: - Work on the vCPU's thread

    // Runs `work` on this vCPU's thread and waits for it. The thread serves it while the vCPU is off or its machine
    // holds it out of the guest, so the caller holds the machine first.
    func perform<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) throws -> Value {
        let reply = Reply<Value>()
        let letter = Letter { delivered in
            reply.finish(delivered ? Result(catching: work) : .failure(HypervisorError.cpuStopped(self.index)))
        }
        let isPosted = condition.withLock {
            guard !isMailClosed else { return false }
            mail.append(letter)
            condition.broadcast()
            return true
        }
        guard isPosted else { throw HypervisorError.cpuStopped(index) }
        machine.gate.wakeHeld()
        return try reply.value()
    }

    var hasMail: Bool {
        condition.withLock { !mail.isEmpty }
    }

    // On this vCPU's thread, holding no lock.
    func serveMail() {
        let letters = condition.withLock {
            defer { mail.removeAll() }
            return mail
        }
        for letter in letters {
            letter.deliver(true)
        }
    }

    private func closeMail() {
        let letters = condition.withLock {
            isMailClosed = true
            defer { mail.removeAll() }
            return mail
        }
        for letter in letters {
            letter.deliver(false)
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
        for (register, value) in initialHypervisorInterface {
            try register.write(value, to: handle)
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
        withExtendedLifetime(machine) {
            defer {
                lateTimer?.stop()
                logLateTimer()
                closeMail()
                hv_vcpu_destroy(handle)
            }
            do {
                while let start = waitForPowerOn() {
                    if case .firmware(let entry, let context) = start {
                        try restoreRegisters()
                        try set(.pc, entry)
                        try set(.x(0), context)
                        // EL1 with SP_EL1, or EL2 with SP_EL2, and every exception masked, as after a reset.
                        try set(.cpsr, hasEL2 ? GuestEL2.startState : 0x3C5)
                    }
                    try execute()
                    lateTimer?.arm(at: nil)
                    powerOff()
                }
            } catch {
                machine.fail(String(describing: error))
            }
        }
    }

    private func waitForPowerOn() -> Start? {
        beginIdle()
        defer { endIdle() }
        condition.lock()
        defer { condition.unlock() }
        while !machine.isStopping {
            if !mail.isEmpty {
                let letters = mail
                mail.removeAll()
                condition.unlock()
                for letter in letters {
                    letter.deliver(true)
                }
                condition.lock()
                continue
            }
            if let next = start {
                start = nil
                guard next.generation == machine.resets else { continue }
                isOn = true
                generation = next.generation
                return next.kind
            }
            condition.wait()
        }
        return nil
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
            guard let offset = machine.gate.enter(serving: self) else { return }
            defer { machine.gate.leave() }
            try followCounter(to: offset)
            try updateTimer()
            try watchLateTimer()
            try check(hv_vcpu_run(handle), "hv_vcpu_run")
            if sampleRequested.load(ordering: .acquiring), sampleRequested.exchange(false, ordering: .acquiring) {
                recordActivity()
            }
            switch exit.pointee.reason {
            case HV_EXIT_REASON_EXCEPTION:
                if try handle(exit.pointee.exception) == .poweredOff {
                    powerOff()
                    return
                }
            case HV_EXIT_REASON_VTIMER_ACTIVATED:
                if let lateTimer, GuestEL2.isAtEL2(cpsr: try get(.cpsr)) {
                    lateTimer.reported.add(1, ordering: .relaxed)
                }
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
            let address = exception.physical_address
            switch try Self.route(
                dataAbort: syndrome, at: address, hostVisible: machine.hostVisible, framebuffer: machine.framebuffer)
            {
            case .again(let fault, let region):
                if fault.isFirst { noteScratch(fault, in: region, syndrome: syndrome, address: address) }
            case .device:
                try accessDevice(syndrome: syndrome, address: address)
                try advance()
            }
        case 0x16:
            if hasEL2 { try noteHypervisorCall() }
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

    enum DataAbort: Equatable {
        // The PC stays: the instruction runs again on the page the region behind `bar` holds now.
        case again(HostVisibleRegion.Fault, bar: Int = 2)
        case device
    }

    // Outside the GPU's memory only an abort with ISV can be decoded (ARM DDI 0487, ESR_EL2.ISS for data aborts):
    // its host-visible region behind BAR 2, and for a Windows guest BAR 0's framebuffer.
    static func route(
        dataAbort syndrome: UInt64, at address: UInt64, hostVisible: HostVisibleRegion?,
        framebuffer: HostVisibleRegion? = nil
    ) throws -> DataAbort {
        let regions = [hostVisible, framebuffer].compactMap(\.self)
        // Translation faults only (DFSC 0b0001xx): any other fault on a page the region maps would come back at once.
        let isTranslation = syndrome & 0x3C == 0x04
        if isTranslation {
            for region in regions {
                if let fault = region.fault(at: address) { return .again(fault, bar: region.bar) }
            }
        }
        guard syndrome & (1 << 24) != 0 else {
            for region in regions {
                guard let state = region.state(at: address) else { continue }
                let kind = isTranslation ? "" : ", not a translation fault,"
                Self.logger.notice(
                    "The guest's data abort at \(ProcessorIdentity.hex(address), privacy: .public) (syndrome \(ProcessorIdentity.hex(syndrome), privacy: .public))\(kind, privacy: .public) stops the machine in the GPU's \(region.name, privacy: .public): \(state, privacy: .public) (ADR-0193)"
                )
            }
            throw HypervisorError.unhandledException(syndrome: syndrome, address: address)
        }
        return .device
    }

    // Once a run, as a guest can repeat the fault; the stop's line counts them (ADR-0193).
    private func noteScratch(_ fault: HostVisibleRegion.Fault, in bar: Int, syndrome: UInt64, address: UInt64) {
        let access = syndrome & (1 << 6) != 0 ? "wrote" : "read"
        let pc = (try? get(.pc)).map(ProcessorIdentity.hex) ?? "unknown"
        let rule =
            fault == .stale(isFirst: true)
            ? "BAR \(bar) no longer decodes there, so such accesses get a scratch page as a PCI bus drops them"
            : "such pages get a scratch page"
        Self.logger.notice(
            "vCPU \(self.index) \(access, privacy: .public) the GPU's BAR \(bar) at \(ProcessorIdentity.hex(address), privacy: .public), where nothing is mapped, from PC \(pc, privacy: .public) (syndrome \(ProcessorIdentity.hex(syndrome), privacy: .public)): \(rule, privacy: .public) (ADR-0193)"
        )
    }

    // A data abort on a device register, with ISV (ARM DDI 0487, ESR_EL2.ISS for data aborts).
    private func accessDevice(syndrome: UInt64, address: UInt64) throws {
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

    // A trapped MRS or MSR (ARM DDI 0487, ESR_EL2.ISS for EC 0x18): reads give 0 and writes are ignored. Each is logged
    // at debug level, which costs nothing unless something streams it (ADR-0096).
    private func accessSystemRegister(syndrome: UInt64) throws {
        Self.logger.debug("\(Self.trappedRegister(syndrome: syndrome), privacy: .public)")
        let isRead = syndrome & 1 != 0
        let register = Int((syndrome >> 5) & 0x1F)
        // A machine with EL2 reads and writes the registers Hypervisor.framework keeps for it (ADR-0205).
        if hasEL2, let kept = GuestEL2.passedThrough[GuestEL2.encoding(ofSyndrome: syndrome)] {
            if isRead {
                var value: UInt64 = 0
                try check(hv_vcpu_get_sys_reg(handle, kept.register, &value), "hv_vcpu_get_sys_reg(\(kept.name))")
                if register != 31 { try set(.x(register), value) }
            } else {
                let value = register == 31 ? 0 : try get(.x(register))
                try check(hv_vcpu_set_sys_reg(handle, kept.register, value), "hv_vcpu_set_sys_reg(\(kept.name))")
            }
            return
        }
        if isRead, register != 31 {
            try set(.x(register), 0)
        }
    }

    // The register by its encoding, as Arm's S<op0>_<op1>_C<n>_C<m>_<op2> names it.
    static func trappedRegister(syndrome: UInt64) -> String {
        let field = { (shift: UInt64, width: UInt64) in (syndrome >> shift) & (1 << width - 1) }
        let access = syndrome & 1 != 0 ? "MRS" : "MSR"
        return "Trapped \(access) S\(field(20, 2))_\(field(14, 3))_C\(field(10, 4))_C\(field(1, 4))_\(field(17, 3))"
    }

    // What vCPU 0 logs of the machine's MIDR_EL1: nothing when the framework gave it already.
    static func processorIDNote(given: UInt64, wanted: UInt32, result: hv_return_t, readBack: UInt64)
        -> (type: OSLogType, message: String)?
    {
        let wantedHex = ProcessorIdentity.hex(UInt64(wanted))
        guard readBack == UInt64(wanted) else {
            return (
                .error,
                "Hypervisor.framework did not take the machine's MIDR_EL1 \(wantedHex) "
                    + "(\(String(UInt32(bitPattern: result), radix: 16))): its guest reads this Mac's "
                    + "\(ProcessorIdentity.hex(readBack)), and SMBIOS still names \(wantedHex) (ADR-0096)."
            )
        }
        guard given != readBack else { return nil }
        return (
            .info,
            "Hypervisor.framework gives MIDR_EL1 \(ProcessorIdentity.hex(given)); the machine keeps \(wantedHex) "
                + "(ADR-0096)."
        )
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

    // At EL2 ISTATUS follows the count before each entry, and a late timer gets INTID 27 (ADR-0205).
    private func watchLateTimer() throws {
        guard let lateTimer else { return }
        guard GuestEL2.isAtEL2(cpsr: try get(.cpsr)) else {
            lateTimer.arm(at: nil)
            return
        }
        var control: UInt64 = 0
        var compare: UInt64 = 0
        try check(hv_vcpu_get_sys_reg(handle, HV_SYS_REG_CNTV_CTL_EL0, &control), "hv_vcpu_get_sys_reg")
        try check(hv_vcpu_get_sys_reg(handle, HV_SYS_REG_CNTV_CVAL_EL0, &compare), "hv_vcpu_get_sys_reg")
        guard control & LateTimerWatch.enable != 0 else {
            lateTimer.arm(at: nil)
            return
        }
        var frameworkOffset: UInt64 = 0
        var guestOffset: UInt64 = 0
        try check(hv_vcpu_get_vtimer_offset(handle, &frameworkOffset), "hv_vcpu_get_vtimer_offset")
        try check(hv_vcpu_get_sys_reg(handle, HV_SYS_REG_CNTVOFF_EL2, &guestOffset), "hv_vcpu_get_sys_reg")
        let offset = LateTimerWatch.offset(framework: frameworkOffset, guest: guestOffset)
        let now = mach_absolute_time() &- offset
        let shown = LateTimerWatch.control(control, compare: compare, now: now)
        if shown != control {
            try check(hv_vcpu_set_sys_reg(handle, HV_SYS_REG_CNTV_CTL_EL0, shown), "hv_vcpu_set_sys_reg")
        }
        guard let deadline = LateTimerWatch.deadline(control: control, compare: compare) else {
            lateTimer.arm(at: nil)
            return
        }
        if LateTimerWatch.isLate(deadline: deadline, now: now), try !isTimerInterruptHeld() {
            try check(
                hv_gic_set_redistributor_reg(handle, HV_GIC_REDISTRIBUTOR_REG_GICR_ISPENDR0, 1 << Self.timerInterrupt),
                "hv_gic_set_redistributor_reg")
            let raised = lateTimer.raised.add(1, ordering: .relaxed).newValue
            if raised == 1 {
                Self.logger.notice(
                    "vCPU \(self.index) raised its virtual timer at EL2 itself, \(Self.seconds(ticks: now - deadline) * 1000, format: .fixed(precision: 1)) ms after its deadline: the GIC had not (ADR-0205)"
                )
            }
        }
        lateTimer.arm(at: LateTimerWatch.nextCheck(deadline: deadline, now: now).map { $0 &+ offset })
    }

    private func isTimerInterruptHeld() throws -> Bool {
        var pending: UInt64 = 0
        var active: UInt64 = 0
        try check(
            hv_gic_get_redistributor_reg(handle, HV_GIC_REDISTRIBUTOR_REG_GICR_ISPENDR0, &pending),
            "hv_gic_get_redistributor_reg")
        try check(
            hv_gic_get_redistributor_reg(handle, HV_GIC_REDISTRIBUTOR_REG_GICR_ISACTIVER0, &active),
            "hv_gic_get_redistributor_reg")
        return (pending | active) & 1 << Self.timerInterrupt != 0
    }

    // What the run measures: how often the engine raised the timer at EL2, and how often the framework reported it.
    private func logLateTimer() {
        guard let lateTimer else { return }
        let raised = lateTimer.raised.load(ordering: .relaxed)
        let reported = lateTimer.reported.load(ordering: .relaxed)
        Self.logger.notice(
            "vCPU \(self.index) at EL2: the engine raised the virtual timer \(raised) times, Hypervisor.framework reported it \(reported) times (ADR-0205)"
        )
    }

    // Once a run: PSCI comes through SMC on a machine with EL2, so an HVC that leaves the guest is the run's to see.
    private func noteHypervisorCall() throws {
        guard !loggedHypervisorCall else { return }
        loggedHypervisorCall = true
        let state = ProcessorIdentity.hex(try get(.cpsr))
        let function = ProcessorIdentity.hex(try get(.x(0)))
        Self.logger.notice(
            "vCPU \(self.index) left the guest with an HVC at CPSR \(state, privacy: .public), function \(function, privacy: .public) (ADR-0205)"
        )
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
        return LateTimerWatch.deadline(control: control, compare: compare)
    }

    // Hypervisor.framework sets the offset only on the vCPU's own thread (ADR-0046).
    private func followCounter(to machineOffset: UInt64) throws {
        guard machineOffset != counterOffset else { return }
        var offset: UInt64 = 0
        try check(hv_vcpu_get_vtimer_offset(handle, &offset), "hv_vcpu_get_vtimer_offset")
        try check(
            hv_vcpu_set_vtimer_offset(handle, offset &+ (machineOffset &- counterOffset)), "hv_vcpu_set_vtimer_offset")
        counterOffset = machineOffset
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
        beginIdle()
        defer { endIdle() }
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

    // MARK: - Activity (ADR-0076)

    func requestSample() {
        sampleRequested.store(true, ordering: .releasing)
    }

    func sample(at now: UInt64) -> ActivityMeter.VCPUSample? {
        activity.withLock { $0.sample(at: now) }
    }

    // On the vCPU's thread, as it begins to wait in the engine, with no guest to run until `endIdle`.
    func beginIdle() {
        guard let waited = waitedForInterrupts() else { return }
        let now = mach_absolute_time()
        activity.withLock { $0.beginIdle(waited: waited, at: now) }
    }

    func endIdle() {
        let now = mach_absolute_time()
        activity.withLock { $0.endIdle(at: now) }
    }

    private func recordActivity() {
        guard let waited = waitedForInterrupts() else { return }
        let now = mach_absolute_time()
        activity.withLock { $0.record(waited: waited, at: now) }
    }

    // How long the guest waited at WFI in Hypervisor.framework, which only the vCPU's thread may ask.
    private func waitedForInterrupts() -> UInt64? {
        guard let readWaitTime else { return nil }
        var time: UInt64 = 0
        let result = readWaitTime(handle, &time)
        guard result != HV_SUCCESS else { return time }
        let isFirst = activity.withLock { record in
            defer { record.markUnavailable() }
            return !record.isUnavailable
        }
        if isFirst {
            Self.logger.error(
                "vCPU \(self.index) cannot read its time at WFI (\(String(UInt32(bitPattern: result), radix: 16), privacy: .public)), so the machine reports no activity"
            )
        }
        return nil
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

// MARK: - Saving and restoring (ADR-0064)

extension VirtualCPU {
    // What a vCPU holds, taken on its own thread while its machine holds it out of the guest.
    struct SavedState: Codable, Equatable, Sendable {
        // X0 to X30, PC, CPSR, FPCR and FPSR.
        var registers: [UInt64]
        // Q0 to Q31, 16 bytes each.
        var vectors: Data
        // The registers of `savedRegisters` the vCPU accepted.
        var systemRegisters: [RegisterValue]
        // The ICC registers, in the order a restore writes them.
        var interface: [RegisterValue]
        // ICC_RPR_EL1, which is read-only: a restore compares it.
        var runningPriority: UInt64
        // Nil where Hypervisor.framework could not tell, before macOS 27 (ADR-0221).
        var hasPendingError: Bool?
        var matrix: SMEState?
        var isTimerMasked: Bool
        var isTimerInjected: Bool
        var power: Power
        // With EL2, ICC_SRE_EL2 and the ICH registers, in the order a restore writes them; absent without it, so a
        // machine without EL2 saves what it did before (ADR-0205).
        var hypervisorInterface: [RegisterValue]? = nil

        func problems(at index: Int, on host: MachineState.Host) -> [String] {
            var problems: [String] = []
            if registers.count != VirtualCPU.generalRegisters.count || vectors.count != 32 * 16
                || interface.map(\.id) != VirtualCPU.savedInterfaceRegisters.map({ UInt32($0.rawValue) })
            {
                problems.append("vCPU \(index)'s registers are incomplete")
            }
            let refused = systemRegisters.map(\.id).filter { !host.systemRegisters.contains($0) }
            if !refused.isEmpty {
                problems.append(
                    "vCPU \(index) holds \(refused.map(VirtualCPU.name(of:)).joined(separator: ", ")), which a vCPU here "
                        + "does not take")
            }
            if (hypervisorInterface ?? []).contains(where: { !host.hypervisorInterfaceRegisters.contains($0.id) }) {
                problems.append("vCPU \(index) holds GIC hypervisor registers, which a vCPU here does not take")
            }
            if hasPendingError == true, !host.macOS.has(.pendingSError) {
                problems.append(VirtualCPU.pendingErrorRefusal(index))
            }
            switch (matrix, host.streamingVectorLength) {
            case (nil, _):
                break
            case (_?, nil):
                problems.append("vCPU \(index) used SME, which this host lacks")
            case (let matrix?, let length?):
                if !matrix.fits(vectorLength: length) {
                    problems.append(
                        "vCPU \(index)'s SME registers are not of this host's vector length, \(length) bytes")
                }
            }
            return problems
        }
    }

    // SME's state: streaming mode and array storage (PSTATE.SM and PSTATE.ZA), and the registers each makes readable.
    struct SMEState: Codable, Equatable, Sendable {
        var isStreaming: Bool
        var hasArrayStorage: Bool
        // Z0 to Z31 and P0 to P15, while streaming.
        var vectors: [Data]
        var predicates: [Data]
        // ZA and ZT0, while array storage is on.
        var array: Data?
        var lookupTable: Data?

        func fits(vectorLength length: Int) -> Bool {
            let vectorsFit =
                isStreaming
                ? vectors.count == 32 && vectors.allSatisfy { $0.count == length } && predicates.count == 16
                    && predicates.allSatisfy { $0.count == length / 8 }
                : vectors.isEmpty && predicates.isEmpty
            let arrayFits =
                hasArrayStorage
                ? array?.count == length * length && lookupTable?.count == 64 : array == nil && lookupTable == nil
            return vectorsFit && arrayFits
        }
    }

    enum Power: Codable, Equatable, Sendable {
        case on(generation: Int)
        // With the start a CPU_ON gave it, which it had not taken yet.
        case off(start: FirmwareStart?)

        // How the vCPU starts again: as of the machine's reset `resets`, as when it was saved. A start of an earlier
        // reset is dropped, as the saved machine would have.
        func start(atReset resets: Int) -> Start? {
            switch self {
            case .on(let generation):
                generation == resets ? .resume : nil
            case .off(let firmware?) where firmware.generation == resets:
                .firmware(entry: firmware.entry, context: firmware.context)
            case .off:
                nil
            }
        }
    }

    struct FirmwareStart: Codable, Equatable, Sendable {
        var entry: UInt64
        var context: UInt64
        var generation: Int
    }

    // Every EL0 and EL1 register of hv_sys_reg_t but the ID registers and MPIDR_EL1, which the processor's identity
    // covers, and CNTP_TVAL_EL0, which is CNTP_CVAL_EL0 seen from the count. Both timers' compare values stay as they
    // are: the guest's physical count is its virtual count (GuestCounter).
    static let savedRegisters: [(register: hv_sys_reg_t, name: String)] =
        (0..<16).flatMap { number in
            [("DBGBVR", 4), ("DBGBCR", 5), ("DBGWVR", 6), ("DBGWCR", 7)].map { prefix, offset in
                (hv_sys_reg_t(rawValue: 0x8000 + UInt16(number * 8 + offset)), "\(prefix)\(number)_EL1")
            }
        } + [
            (HV_SYS_REG_MDCCINT_EL1, "MDCCINT_EL1"), (HV_SYS_REG_MDSCR_EL1, "MDSCR_EL1"),
            (HV_SYS_REG_SCTLR_EL1, "SCTLR_EL1"), (HV_SYS_REG_ACTLR_EL1, "ACTLR_EL1"),
            (HV_SYS_REG_CPACR_EL1, "CPACR_EL1"), (HV_SYS_REG_SMPRI_EL1, "SMPRI_EL1"), (HV_SYS_REG_SMCR_EL1, "SMCR_EL1"),
            (HV_SYS_REG_TTBR0_EL1, "TTBR0_EL1"), (HV_SYS_REG_TTBR1_EL1, "TTBR1_EL1"), (HV_SYS_REG_TCR_EL1, "TCR_EL1"),
            (HV_SYS_REG_APIAKEYLO_EL1, "APIAKEYLO_EL1"), (HV_SYS_REG_APIAKEYHI_EL1, "APIAKEYHI_EL1"),
            (HV_SYS_REG_APIBKEYLO_EL1, "APIBKEYLO_EL1"), (HV_SYS_REG_APIBKEYHI_EL1, "APIBKEYHI_EL1"),
            (HV_SYS_REG_APDAKEYLO_EL1, "APDAKEYLO_EL1"), (HV_SYS_REG_APDAKEYHI_EL1, "APDAKEYHI_EL1"),
            (HV_SYS_REG_APDBKEYLO_EL1, "APDBKEYLO_EL1"), (HV_SYS_REG_APDBKEYHI_EL1, "APDBKEYHI_EL1"),
            (HV_SYS_REG_APGAKEYLO_EL1, "APGAKEYLO_EL1"), (HV_SYS_REG_APGAKEYHI_EL1, "APGAKEYHI_EL1"),
            (HV_SYS_REG_SPSR_EL1, "SPSR_EL1"), (HV_SYS_REG_ELR_EL1, "ELR_EL1"), (HV_SYS_REG_SP_EL0, "SP_EL0"),
            (HV_SYS_REG_AFSR0_EL1, "AFSR0_EL1"), (HV_SYS_REG_AFSR1_EL1, "AFSR1_EL1"), (HV_SYS_REG_ESR_EL1, "ESR_EL1"),
            (HV_SYS_REG_FAR_EL1, "FAR_EL1"), (HV_SYS_REG_PAR_EL1, "PAR_EL1"), (HV_SYS_REG_MAIR_EL1, "MAIR_EL1"),
            (HV_SYS_REG_AMAIR_EL1, "AMAIR_EL1"), (HV_SYS_REG_VBAR_EL1, "VBAR_EL1"),
            (HV_SYS_REG_CONTEXTIDR_EL1, "CONTEXTIDR_EL1"), (HV_SYS_REG_TPIDR_EL1, "TPIDR_EL1"),
            (HV_SYS_REG_SCXTNUM_EL1, "SCXTNUM_EL1"), (HV_SYS_REG_CNTKCTL_EL1, "CNTKCTL_EL1"),
            (HV_SYS_REG_CSSELR_EL1, "CSSELR_EL1"), (HV_SYS_REG_TPIDR_EL0, "TPIDR_EL0"),
            (HV_SYS_REG_TPIDRRO_EL0, "TPIDRRO_EL0"), (HV_SYS_REG_TPIDR2_EL0, "TPIDR2_EL0"),
            (HV_SYS_REG_SCXTNUM_EL0, "SCXTNUM_EL0"), (HV_SYS_REG_CNTV_CTL_EL0, "CNTV_CTL_EL0"),
            (HV_SYS_REG_CNTV_CVAL_EL0, "CNTV_CVAL_EL0"), (HV_SYS_REG_SP_EL1, "SP_EL1"),
            (HV_SYS_REG_CNTP_CTL_EL0, "CNTP_CTL_EL0"), (HV_SYS_REG_CNTP_CVAL_EL0, "CNTP_CVAL_EL0"),
        ]

    static func name(of register: hv_sys_reg_t) -> String {
        name(of: UInt32(register.rawValue))
    }

    static func name(of id: UInt32) -> String {
        (savedRegisters + GuestEL2.registers).first { UInt32($0.register.rawValue) == id }?.name
            ?? "system register 0x\(String(id, radix: 16))"
    }

    static let generalRegisters: [hv_reg_t] =
        (0..<31).map { hv_reg_t(rawValue: HV_REG_X0.rawValue + UInt32($0)) } + [
            HV_REG_PC, HV_REG_CPSR, HV_REG_FPCR, HV_REG_FPSR,
        ]

    // In the order QEMU's hvf GIC restores them, after the GIC; the running priority is read-only.
    static let savedInterfaceRegisters: [hv_gic_icc_reg_t] = [
        HV_GIC_ICC_REG_SRE_EL1, HV_GIC_ICC_REG_CTLR_EL1, HV_GIC_ICC_REG_IGRPEN0_EL1, HV_GIC_ICC_REG_IGRPEN1_EL1,
        HV_GIC_ICC_REG_PMR_EL1, HV_GIC_ICC_REG_BPR0_EL1, HV_GIC_ICC_REG_BPR1_EL1, HV_GIC_ICC_REG_AP0R0_EL1,
        HV_GIC_ICC_REG_AP1R0_EL1,
    ]

    // SME's largest streaming vector length in bytes, which the Z, P and ZA registers are read and written at; nil on a
    // Mac without SME.
    static let streamingVectorLength: Int? = {
        var length = 0
        return hv_sme_config_get_max_svl_bytes(&length) == HV_SUCCESS ? length : nil
    }()

    // The ID registers as this vCPU's guest reads them. On the vCPU's thread.
    func featureRegisters() -> [String: UInt64] {
        var values: [String: UInt64] = [:]
        for register in ProcessorIdentity.featureRegisters(on: macOS) {
            var value: UInt64 = 0
            if hv_vcpu_get_sys_reg(handle, register.register, &value) == HV_SUCCESS {
                values[register.name] = value
            }
        }
        return values
    }

    // On the vCPU's thread.
    func capturedState() throws -> SavedState {
        var vectors = Data(capacity: 32 * 16)
        for number in 0..<32 {
            var value = hv_simd_fp_uchar16_t()
            try check(hv_vcpu_get_simd_fp_reg(handle, Self.vector(number), &value), "hv_vcpu_get_simd_fp_reg")
            withUnsafeBytes(of: value) { vectors.append(contentsOf: $0) }
        }
        var hasPendingError: Bool?
        if macOS.has(.pendingSError), #available(macOS 27.0, *) {
            var pending = false
            try check(hv_vcpu_get_serror(handle, &pending), "hv_vcpu_get_serror")
            hasPendingError = pending
        }
        var isTimerMasked = false
        try check(hv_vcpu_get_vtimer_mask(handle, &isTimerMasked), "hv_vcpu_get_vtimer_mask")
        return SavedState(
            registers: try Self.generalRegisters.map { register in
                var value: UInt64 = 0
                try check(hv_vcpu_get_reg(handle, register, &value), "hv_vcpu_get_reg")
                return value
            },
            vectors: vectors,
            systemRegisters: try acceptedRegisters.map {
                RegisterValue(id: UInt32($0.rawValue), value: try systemRegister($0))
            },
            interface: try Self.savedInterfaceRegisters.map {
                RegisterValue(id: UInt32($0.rawValue), value: try interfaceRegister($0))
            },
            runningPriority: try interfaceRegister(HV_GIC_ICC_REG_RPR_EL1), hasPendingError: hasPendingError,
            matrix: try capturedSME(), isTimerMasked: isTimerMasked, isTimerInjected: timerInjected, power: power,
            hypervisorInterface: try capturedHypervisorInterface())
    }

    // Nil without EL2, so that such a machine saves what it did before (ADR-0205).
    private func capturedHypervisorInterface() throws -> [RegisterValue]? {
        guard hasEL2 else { return nil }
        return try acceptedHypervisorInterface.map { register in
            guard let value = register.read(handle) else {
                throw HypervisorError.call(
                    "hv_gic_get_ich_reg(\(register.id))", hv_return_t(truncatingIfNeeded: HV_ERROR))
            }
            return RegisterValue(id: register.id, value: value)
        }
    }

    // On the vCPU's thread, after its ID registers and the GIC, and before any vCPU runs. Every vCPU gets the same
    // `counterOffset`, so their counters agree. The vCPU then starts where it was, without the warm reset's registers,
    // as of this machine's last reset, which stands for the saved machine's.
    func restoreState(_ saved: SavedState, savedAtReset savedResets: Int, counterOffset: UInt64) throws {
        try write(Self.systemRegisterWrites(of: saved, hasEL2: hasEL2))
        // Setting SME's state zeroes the Z and P registers and sets FPSR's flags, so it comes before them.
        if let matrix = saved.matrix {
            try restoreSME(matrix)
        }
        // While streaming, the Q registers are the low bits of the Z registers, which are restored already.
        if saved.matrix?.isStreaming != true {
            for number in 0..<32 {
                var value = hv_simd_fp_uchar16_t()
                let start = saved.vectors.startIndex + number * 16
                withUnsafeMutableBytes(of: &value) { bytes in
                    _ = saved.vectors.copyBytes(to: bytes, from: start..<start + 16)
                }
                try check(hv_vcpu_set_simd_fp_reg(handle, Self.vector(number), value), "hv_vcpu_set_simd_fp_reg")
            }
        }
        try write(Self.generalRegisterWrites(of: saved))
        // A register already at its value is left alone: SRE, for one, may take no write.
        for entry in saved.interface {
            let register = hv_gic_icc_reg_t(rawValue: UInt16(truncatingIfNeeded: entry.id))
            guard try interfaceRegister(register) != entry.value else { continue }
            try check(hv_gic_set_icc_reg(handle, register, entry.value), "hv_gic_set_icc_reg(\(entry.id))")
        }
        for entry in saved.hypervisorInterface ?? [] {
            guard let register = acceptedHypervisorInterface.first(where: { $0.id == entry.id }) else {
                throw HypervisorError.savedStateUnusable("vCPU \(index) does not take GIC register \(entry.id)")
            }
            guard register.read(handle) != entry.value else { continue }
            try register.write(entry.value, to: handle)
        }
        if macOS.has(.pendingSError), #available(macOS 27.0, *) {
            try check(hv_vcpu_set_serror(handle, saved.hasPendingError ?? false), "hv_vcpu_set_serror")
        } else if saved.hasPendingError == true {
            throw HypervisorError.savedStateUnusable(Self.pendingErrorRefusal(index))
        }
        try check(hv_vcpu_set_vtimer_offset(handle, counterOffset), "hv_vcpu_set_vtimer_offset")
        self.counterOffset = counterOffset
        try check(hv_vcpu_set_vtimer_mask(handle, saved.isTimerMasked), "hv_vcpu_set_vtimer_mask")
        timerInjected = saved.isTimerInjected
        let runningPriority = try interfaceRegister(HV_GIC_ICC_REG_RPR_EL1)
        if runningPriority != saved.runningPriority {
            Self.logger.notice(
                "vCPU \(self.index)'s running priority is \(runningPriority) after its restore, and was \(saved.runningPriority)"
            )
        }
        let resets = machine.resets
        condition.withLock {
            isOn = false
            start = saved.power.start(atReset: savedResets).map { ($0, resets) }
            condition.broadcast()
        }
    }

    enum RegisterWrite: Equatable {
        case general(hv_reg_t, UInt64)
        case system(hv_sys_reg_t, UInt64)
    }

    // With EL2, at EL2h: EL2's registers written below it read back, yet the guest's calls into EL2 fail (ADR-0205).
    static func systemRegisterWrites(of saved: SavedState, hasEL2: Bool) -> [RegisterWrite] {
        let atEL2: [RegisterWrite] = hasEL2 ? [.general(HV_REG_CPSR, GuestEL2.startState)] : []
        return atEL2
            + saved.systemRegisters.map {
                .system(hv_sys_reg_t(rawValue: UInt16(truncatingIfNeeded: $0.id)), $0.value)
            }
    }

    // CPSR among them, which puts the vCPU back at the level it was saved at.
    static func generalRegisterWrites(of saved: SavedState) -> [RegisterWrite] {
        zip(generalRegisters, saved.registers).map { .general($0, $1) }
    }

    private func write(_ writes: [RegisterWrite]) throws {
        for write in writes {
            switch write {
            case .general(let register, let value):
                try check(hv_vcpu_set_reg(handle, register, value), "hv_vcpu_set_reg")
            case .system(let register, let value):
                try check(
                    hv_vcpu_set_sys_reg(handle, register, value), "hv_vcpu_set_sys_reg(\(Self.name(of: register)))")
            }
        }
    }

    static func pendingErrorRefusal(_ index: Int) -> String {
        "vCPU \(index)'s saved memory has a pending SError, which macOS restores from macOS "
            + "\(MacOSFeature.pendingSError.minimum.shortDescription) on"
    }

    // On the vCPU's thread, before the GIC and anything else of the restore. The framework may not take an ID register
    // back, and then it has to read as saved already.
    func restoreFeatureRegisters(_ features: [String: UInt64]) throws {
        for register in ProcessorIdentity.featureRegisters(on: macOS)
        where register.name != ProcessorIdentity.setAtCreation {
            guard let saved = features[register.name] else { continue }
            let result = hv_vcpu_set_sys_reg(handle, register.register, saved)
            let here = try systemRegister(register.register)
            guard here == saved else {
                throw HypervisorError.savedStateUnusable(
                    "Hypervisor.framework does not take \(register.name) back (\(String(UInt32(bitPattern: result), radix: 16))): "
                        + "it is \(ProcessorIdentity.hex(saved)) in the saved state and \(ProcessorIdentity.hex(here)) here"
                )
            }
        }
    }

    private var power: Power {
        condition.withLock {
            if isOn {
                return .on(generation: generation)
            }
            switch start?.kind {
            case .resume?:
                return .on(generation: start?.generation ?? generation)
            case .firmware(let entry, let context)?:
                return .off(start: FirmwareStart(entry: entry, context: context, generation: start?.generation ?? 0))
            case nil:
                return .off(start: nil)
            }
        }
    }

    // A vCPU with EL2 has no SME (ADR-0205).
    private func capturedSME() throws -> SMEState? {
        guard !hasEL2, let length = Self.streamingVectorLength else { return nil }
        var state = hv_vcpu_sme_state_t()
        try check(hv_vcpu_get_sme_state(handle, &state), "hv_vcpu_get_sme_state")
        var matrix = SMEState(
            isStreaming: state.streaming_sve_mode_enabled, hasArrayStorage: state.za_storage_enabled, vectors: [],
            predicates: [])
        if matrix.isStreaming {
            matrix.vectors = try (0..<32).map { number in
                try Self.bytes(length, "hv_vcpu_get_sme_z_reg") {
                    hv_vcpu_get_sme_z_reg(handle, Self.matrixVector(number), $0, length)
                }
            }
            matrix.predicates = try (0..<16).map { number in
                try Self.bytes(length / 8, "hv_vcpu_get_sme_p_reg") {
                    hv_vcpu_get_sme_p_reg(handle, Self.predicate(number), $0, length / 8)
                }
            }
        }
        if matrix.hasArrayStorage {
            matrix.array = try Self.bytes(length * length, "hv_vcpu_get_sme_za_reg") {
                hv_vcpu_get_sme_za_reg(handle, $0, length * length)
            }
            var table = hv_sme_zt0_uchar64_t()
            try check(hv_vcpu_get_sme_zt0_reg(handle, &table), "hv_vcpu_get_sme_zt0_reg")
            matrix.lookupTable = withUnsafeBytes(of: table) { Data($0) }
        }
        return matrix
    }

    private func restoreSME(_ matrix: SMEState) throws {
        var state = hv_vcpu_sme_state_t(
            streaming_sve_mode_enabled: matrix.isStreaming, za_storage_enabled: matrix.hasArrayStorage)
        try check(hv_vcpu_set_sme_state(handle, &state), "hv_vcpu_set_sme_state")
        for (number, value) in matrix.vectors.enumerated() {
            try Self.write(value, "hv_vcpu_set_sme_z_reg") {
                hv_vcpu_set_sme_z_reg(handle, Self.matrixVector(number), $0, $1)
            }
        }
        for (number, value) in matrix.predicates.enumerated() {
            try Self.write(value, "hv_vcpu_set_sme_p_reg") {
                hv_vcpu_set_sme_p_reg(handle, Self.predicate(number), $0, $1)
            }
        }
        if let array = matrix.array {
            try Self.write(array, "hv_vcpu_set_sme_za_reg") { hv_vcpu_set_sme_za_reg(handle, $0, $1) }
        }
        if let lookupTable = matrix.lookupTable {
            var table = hv_sme_zt0_uchar64_t()
            withUnsafeMutableBytes(of: &table) { _ = lookupTable.copyBytes(to: $0) }
            try check(hv_vcpu_set_sme_zt0_reg(handle, &table), "hv_vcpu_set_sme_zt0_reg")
        }
    }

    private func systemRegister(_ register: hv_sys_reg_t) throws -> UInt64 {
        var value: UInt64 = 0
        try check(hv_vcpu_get_sys_reg(handle, register, &value), "hv_vcpu_get_sys_reg(\(Self.name(of: register)))")
        return value
    }

    private func interfaceRegister(_ register: hv_gic_icc_reg_t) throws -> UInt64 {
        var value: UInt64 = 0
        try check(hv_gic_get_icc_reg(handle, register, &value), "hv_gic_get_icc_reg(\(register.rawValue))")
        return value
    }

    private static func vector(_ number: Int) -> hv_simd_fp_reg_t {
        hv_simd_fp_reg_t(rawValue: HV_SIMD_FP_REG_Q0.rawValue + UInt32(number))
    }

    private static func matrixVector(_ number: Int) -> hv_sme_z_reg_t {
        hv_sme_z_reg_t(rawValue: HV_SME_Z_REG_0.rawValue + UInt32(number))
    }

    private static func predicate(_ number: Int) -> hv_sme_p_reg_t {
        hv_sme_p_reg_t(rawValue: HV_SME_P_REG_0.rawValue + UInt32(number))
    }

    private static func bytes(
        _ count: Int, _ function: String, _ read: (UnsafeMutablePointer<UInt8>) -> hv_return_t
    ) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { bytes in
            guard let base = bytes.bindMemory(to: UInt8.self).baseAddress else {
                throw HypervisorError.call(function, hv_return_t(truncatingIfNeeded: HV_BAD_ARGUMENT))
            }
            try check(read(base), function)
        }
        return data
    }

    private static func write(
        _ data: Data, _ function: String, _ write: (UnsafePointer<UInt8>, Int) -> hv_return_t
    ) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.bindMemory(to: UInt8.self).baseAddress else {
                throw HypervisorError.call(function, hv_return_t(truncatingIfNeeded: HV_BAD_ARGUMENT))
            }
            try check(write(base, bytes.count), function)
        }
    }
}

// A value handed back from a vCPU's thread.
private final class Reply<Value: Sendable>: @unchecked Sendable {
    // `condition` guards `result`.
    private let condition = NSCondition()
    private var result: Result<Value, any Error>?

    func finish(_ result: Result<Value, any Error>) {
        condition.withLock {
            self.result = result
            condition.broadcast()
        }
    }

    func value() throws -> Value {
        try condition.withLock {
            while true {
                if let result { return result }
                condition.wait()
            }
        }.get()
    }
}

// What a vCPU needs from the machine around it.
protocol MachineContext: AnyObject, Sendable {
    var bus: MMIOBus { get }
    // The accelerated GPU's memory, which takes faults the bus does not: the host-visible region, and for a Windows
    // guest BAR 0's framebuffer.
    var hostVisible: HostVisibleRegion? { get }
    var framebuffer: HostVisibleRegion? { get }
    var gate: MachineGate { get }
    // How many times the machine has reset.
    var resets: Int { get }
    func cpu(withAffinity mpidr: UInt64) -> VirtualCPU?
    func powerOff()
    func reset()
    func fail(_ reason: String)
}

extension MachineContext {
    var isStopping: Bool {
        gate.isStopping
    }
}
