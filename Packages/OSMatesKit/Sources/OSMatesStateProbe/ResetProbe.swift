import Darwin
import Foundation
import Hypervisor

@testable import OSMatesHypervisor

// Reproduces a reset with an interrupt active on vCPU 0, then EDK2's GIC setup waiting for its timer (ADR-0018).
struct ResetProbe {
    struct Interface: Codable, Equatable {
        // ICC_AP1R0_EL1, a bit for each group 1 priority active.
        var activePriorities: String
        // ICC_RPR_EL1.
        var runningPriority: String
        // GICR_ISACTIVER0, the SGIs and PPIs the redistributor holds active.
        var activeInterrupts: String
    }

    enum PowerOn: String, Codable {
        case engine
        case kept
    }

    struct Plan {
        var priority: UInt64
        // ICC_BPR1_EL1 as the guest sets it after the reset: EDK2 sets 7, Linux 0.
        var binaryPoint: UInt64
        var powerOn: PowerOn
        var takesTheTimer: Bool
    }

    struct Case: Codable {
        var priority: String
        var binaryPoint: UInt64
        var powerOn: PowerOn
        var beforeReset: Interface
        var afterReset: Interface
        var afterPowerOn: Interface
        var takesTheTimer: Bool
        var tookTimer: Bool
        // The probe's CPU time over the wait for the timer, in cores.
        var busyCores: Double
    }

    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    struct Report: Codable {
        var priorityBits = 0
        var createdWith: Interface?
        var cases: [Case] = []
        var failure: String?
        var passed = false
    }

    // The SGI held active, as the handler that was running took it.
    static let activeSGI: UInt32 = 7
    static let timerPriority: UInt64 = 0x80
    // 0x10 is what a Windows bugcheck leaves on the CPUs it stops, 0xC0 a Linux interrupt. With EDK2's binary point a
    // kept priority hides the timer whatever it is; with Linux's, only one of 0x80 or higher would.
    static let plans = [
        Plan(priority: 0x10, binaryPoint: 7, powerOn: .kept, takesTheTimer: false),
        Plan(priority: 0x80, binaryPoint: 7, powerOn: .kept, takesTheTimer: false),
        Plan(priority: 0xC0, binaryPoint: 7, powerOn: .kept, takesTheTimer: false),
        Plan(priority: 0xC0, binaryPoint: 0, powerOn: .kept, takesTheTimer: true),
        Plan(priority: 0x10, binaryPoint: 7, powerOn: .engine, takesTheTimer: true),
    ]

    let machine: ProbeMachine
    var cpu: VirtualCPU { machine.cpus[0] }

    static func run() -> Bool {
        var report = Report()
        defer { emit(report) }
        let machine: ProbeMachine
        do {
            machine = try ProbeMachine(resets: 0)
        } catch {
            report.failure = "cannot create the machine: \(error)"
            return false
        }
        defer { machine.finish() }
        let probe = ResetProbe(machine: machine)
        do {
            report.priorityBits = try probe.priorityBits()
            report.createdWith = try probe.interface()
            Setup.writeMemory(machine.ram)
            try probe.powerOn(keeping: nil, binaryPoint: 7)
            machine.release()
            for plan in plans {
                report.cases.append(try probe.reset(plan, bits: report.priorityBits))
            }
        } catch {
            report.failure = String(describing: error)
        }
        report.failure = report.failure ?? machine.failureReason
        let created = report.createdWith
        // hv_gic_reset clears the redistributor and keeps the CPU interface.
        let expected = report.cases.allSatisfy { item in
            item.afterReset.activePriorities == item.beforeReset.activePriorities
                && item.afterReset.activeInterrupts == "0x0" && item.tookTimer == item.takesTheTimer
                && (item.powerOn == .kept || item.afterPowerOn == created)
        }
        report.passed = report.failure == nil && report.cases.count == plans.count && expected
        return report.passed
    }

    // ICC_CTLR_EL1.PRIbits is one less than the number of priority bits.
    func priorityBits() throws -> Int {
        try cpu.perform { [cpu] in
            Int((try Self.read(HV_GIC_ICC_REG_CTLR_EL1, of: cpu) >> 8) & 0x7) + 1
        }
    }

    // On vCPU 0's thread: it is off, or held at the gate.
    func interface() throws -> Interface {
        try cpu.perform { [cpu] in
            var active: UInt64 = 0
            try check(
                hv_gic_get_redistributor_reg(cpu.handle, HV_GIC_REDISTRIBUTOR_REG_GICR_ISACTIVER0, &active),
                "hv_gic_get_redistributor_reg")
            return Interface(
                activePriorities: ProcessorIdentity.hex(try Self.read(HV_GIC_ICC_REG_AP1R0_EL1, of: cpu)),
                runningPriority: ProcessorIdentity.hex(try Self.read(HV_GIC_ICC_REG_RPR_EL1, of: cpu)),
                activeInterrupts: ProcessorIdentity.hex(active))
        }
    }

    func reset(_ plan: Plan, bits: Int) throws -> Case {
        let level = Int(plan.priority >> (8 - bits))
        guard level < 32 else { throw Failure(description: "\(bits) priority bits, more than AP1R0 holds") }
        machine.hold()
        try cpu.perform { [cpu] in
            try check(
                hv_gic_set_redistributor_reg(
                    cpu.handle, HV_GIC_REDISTRIBUTOR_REG_GICR_IPRIORITYR1,
                    plan.priority << ((Self.activeSGI % 4) * 8)),
                "hv_gic_set_redistributor_reg")
            try check(
                hv_gic_set_redistributor_reg(cpu.handle, HV_GIC_REDISTRIBUTOR_REG_GICR_ISACTIVER0, 1 << Self.activeSGI),
                "hv_gic_set_redistributor_reg")
            try check(hv_gic_set_icc_reg(cpu.handle, HV_GIC_ICC_REG_AP1R0_EL1, 1 << level), "hv_gic_set_icc_reg")
        }
        let beforeReset = try interface()
        machine.release()
        try machine.restart()
        let afterReset = try interface()
        let kept = try cpu.perform { [cpu] in try Self.read(HV_GIC_ICC_REG_AP1R0_EL1, of: cpu) }
        machine.hold()
        let afterPowerOn = try powerOn(keeping: plan.powerOn == .kept ? kept : nil, binaryPoint: plan.binaryPoint)
        let seen = machine.device.reports[0].interrupts.count
        let (cpuTime, wallTime) = (Self.cpuSeconds(), Date.now)
        machine.release()
        let tookTimer = waitUntil(seconds: 2) {
            machine.device.reports[0].interrupts.dropFirst(seen).contains(UInt64(Setup.timerInterrupt))
                || machine.failureReason != nil
        }
        let busyCores = (Self.cpuSeconds() - cpuTime) / Date.now.timeIntervalSince(wallTime)
        if let failure = machine.failureReason { throw Failure(description: failure) }
        return Case(
            priority: ProcessorIdentity.hex(plan.priority), binaryPoint: plan.binaryPoint, powerOn: plan.powerOn,
            beforeReset: beforeReset, afterReset: afterReset, afterPowerOn: afterPowerOn,
            takesTheTimer: plan.takesTheTimer, tookTimer: tookTimer, busyCores: busyCores)
    }

    // With the machine held: vCPU 0 powers on as the engine powers it on, then gets `kept` as its active priorities
    // when given, and starts as the firmware would. Returns its CPU interface as the engine left it.
    @discardableResult
    func powerOn(keeping kept: UInt64?, binaryPoint: UInt64) throws -> Interface {
        guard cpu.powerOn(entry: GuestProgram.code, context: 0, generation: machine.resets),
            waitUntil(seconds: 5, { cpu.isPoweredOn })
        else { throw Failure(description: "vCPU 0 did not power on") }
        let powered = try interface()
        try cpu.perform { [cpu] in
            if let kept {
                try check(hv_gic_set_icc_reg(cpu.handle, HV_GIC_ICC_REG_AP1R0_EL1, kept), "hv_gic_set_icc_reg")
            }
            try Self.startLikeTheFirmware(cpu, binaryPoint: binaryPoint)
        }
        try Self.enableTheDistributor()
        return powered
    }

    // ArmGicV3Dxe: the timer at 0x80 in group 1, nothing masked. The timer fires 0.1 s after the guest runs, and the
    // guest unmasks interrupts as it starts.
    static func startLikeTheFirmware(_ cpu: VirtualCPU, binaryPoint: UInt64) throws {
        let handle = cpu.handle
        let timer = UInt64(Setup.timerInterrupt)
        try check(
            hv_gic_set_redistributor_reg(handle, HV_GIC_REDISTRIBUTOR_REG_GICR_IGROUPR0, 0xFFFF_FFFF),
            "hv_gic_set_redistributor_reg")
        try check(
            hv_gic_set_redistributor_reg(
                handle,
                hv_gic_redistributor_reg_t(
                    rawValue: HV_GIC_REDISTRIBUTOR_REG_GICR_IPRIORITYR0.rawValue + UInt32(timer / 4 * 4)),
                timerPriority << ((timer % 4) * 8)),
            "hv_gic_set_redistributor_reg")
        try check(
            hv_gic_set_redistributor_reg(handle, HV_GIC_REDISTRIBUTOR_REG_GICR_ISENABLER0, 1 << timer),
            "hv_gic_set_redistributor_reg")
        for (register, value) in [
            (HV_GIC_ICC_REG_PMR_EL1, 0xFF), (HV_GIC_ICC_REG_BPR1_EL1, binaryPoint), (HV_GIC_ICC_REG_IGRPEN1_EL1, 1),
        ] as [(hv_gic_icc_reg_t, UInt64)] {
            try check(hv_gic_set_icc_reg(handle, register, value), "hv_gic_set_icc_reg")
        }
        var offset: UInt64 = 0
        try check(hv_vcpu_get_vtimer_offset(handle, &offset), "hv_vcpu_get_vtimer_offset")
        for (register, value) in [
            (HV_SYS_REG_VBAR_EL1, GuestProgram.vectors),
            (HV_SYS_REG_CNTV_CVAL_EL0, mach_absolute_time() &- offset &+ Setup.ticks(0.1)),
            (HV_SYS_REG_CNTV_CTL_EL0, 1),
        ] as [(hv_sys_reg_t, UInt64)] {
            try check(hv_vcpu_set_sys_reg(handle, register, value), "hv_vcpu_set_sys_reg")
        }
        try check(hv_vcpu_set_reg(handle, HV_REG_X10, GuestProgram.device), "hv_vcpu_set_reg")
        try check(hv_vcpu_set_reg(handle, HV_REG_X12, 0), "hv_vcpu_set_reg")
    }

    static func enableTheDistributor() throws {
        var control: UInt64 = 0
        try check(hv_gic_get_distributor_reg(HV_GIC_DISTRIBUTOR_REG_GICD_CTLR, &control), "hv_gic_get_distributor_reg")
        try check(
            hv_gic_set_distributor_reg(HV_GIC_DISTRIBUTOR_REG_GICD_CTLR, control | 0b11), "hv_gic_set_distributor_reg")
    }

    static func read(_ register: hv_gic_icc_reg_t, of cpu: VirtualCPU) throws -> UInt64 {
        var value: UInt64 = 0
        try check(hv_gic_get_icc_reg(cpu.handle, register, &value), "hv_gic_get_icc_reg(\(register.rawValue))")
        return value
    }

    static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return [usage.ru_utime, usage.ru_stime].reduce(0) { $0 + Double($1.tv_sec) + Double($1.tv_usec) / 1e6 }
    }
}
