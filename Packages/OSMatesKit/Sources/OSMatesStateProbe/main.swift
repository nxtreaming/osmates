// The state probe (ADR-0064): one process runs a small guest on two vCPUs and saves its vCPUs, GIC, counter and memory
// with the engine's own code; another restores them into a new VM, reads every register back, and lets the guest take
// its pending interrupts and its timers. It also lists what Hypervisor.framework accepts on this Mac. `reset` checks
// what a reset leaves in a vCPU's GIC CPU interface (ResetProbe). Test support: it imports the engine for
// testing, so it builds in Debug only, and needs the hypervisor entitlement.
//
// Usage: osmates-state-probe save <folder>
//        osmates-state-probe restore <folder> data|registers
//        osmates-state-probe reset
// Prints a JSON report and exits 1 when a check fails.
import Darwin
import Foundation
import Hypervisor

@testable import OSMatesHypervisor

struct FeatureWrite: Codable {
    var register: String
    var value: String
    var takesItsOwnValue: Bool
    var lowered: String?
    var takesALowerValue: Bool?
}

struct SaveReport: Codable {
    var hostBuild: String
    var firstSPI: UInt32
    var interruptCount: UInt32
    var gicDataBytes: Int?
    var acceptedRegisters: [String]
    var refusedRegisters: [String]
    var physicalTimer: Bool
    var streamingVectorLength: Int?
    var defaultVirtualTimerOffsets: [UInt64]
    var featureWrites: [FeatureWrite]
    // The probe's values that a register refused; it keeps its own.
    var refusedValues: [String]
    var guestCounter: UInt64
    var memoryBytesWritten: Int
    // Pages the probe never wrote that the save brought into memory: 0 (ADR-0097).
    var untouchedPagesRead: Int
    var guest: [ProbeDevice.Slot]
    // mach_absolute_time as the guest wrote CNTPCT_EL0, less that count, and CNTPCT_EL0 less the CNTVCT_EL0 read just
    // before it, in microseconds.
    var physicalCountLag: [Double]
    var physicalAfterVirtual: [Double]
    var failure: String?
}

struct RestoreReport: Codable {
    var requestedPath: String
    var usedPath: String?
    var memoryBytesRead: Int
    // Pages the probe never wrote that the restore's read brought into memory: 0 (ADR-0097).
    var untouchedPagesRead: Int
    var memoryMatches: Bool
    var mismatches: [String]
    var guest: [ProbeDevice.Slot]
    var expectedInterrupts: [[UInt64]]
    // The guest's virtual count when it unmasked, less the one its counter would read had it gone on from the save
    // when the probe let it run, in milliseconds.
    var counterDrift: [Double]
    var physicalCountLag: [Double]
    var physicalAfterVirtual: [Double]
    var gicDataRestored: Bool?
    var failure: String?
    var passed: Bool
}

func microseconds(_ ticks: Int64) -> Double {
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    return Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1000
}

func physicalCountLag(_ slots: [ProbeDevice.Slot]) -> [Double] {
    slots.map { microseconds(Int64(bitPattern: $0.hostTime &- $0.physicalCount)) }
}

func physicalAfterVirtual(_ slots: [ProbeDevice.Slot]) -> [Double] {
    slots.map { microseconds(Int64(bitPattern: $0.physicalCount &- $0.virtualCount)) }
}

func waitUntil(seconds: Double, _ condition: () -> Bool) -> Bool {
    let deadline = Date.now.addingTimeInterval(seconds)
    while Date.now < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return condition()
}

func emit(_ report: some Encodable) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(report) {
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }
}

// For each ID register: whether the vCPU takes its own value back, and a value with one field lowered. vCPU 0 gets
// its values back after.
func featureWrites(_ cpu: VirtualCPU) throws -> [FeatureWrite] {
    try cpu.perform {
        ProcessorIdentity.featureRegisters(on: cpu.macOS).compactMap { register in
            var value: UInt64 = 0
            guard hv_vcpu_get_sys_reg(cpu.handle, register.register, &value) == HV_SUCCESS else { return nil }
            var write = FeatureWrite(
                register: register.name, value: ProcessorIdentity.hex(value),
                takesItsOwnValue: hv_vcpu_set_sys_reg(cpu.handle, register.register, value) == HV_SUCCESS)
            if let field = register.fields.first(where: { !$0.isSigned && $0.bits(of: value) != 0 }) {
                let lowered = value - (1 << field.shift)
                var readBack: UInt64 = 0
                let result = hv_vcpu_set_sys_reg(cpu.handle, register.register, lowered)
                _ = hv_vcpu_get_sys_reg(cpu.handle, register.register, &readBack)
                write.lowered = ProcessorIdentity.hex(lowered)
                write.takesALowerValue = result == HV_SUCCESS && readBack == lowered
                _ = hv_vcpu_set_sys_reg(cpu.handle, register.register, value)
            }
            return write
        }
    }
}

// The saving machine has reset twice and the restoring one never, so a restored vCPU starts as of the restoring
// machine's last reset.
let savedResets = 2

func save(into folder: URL) -> Bool {
    var report = SaveReport(
        hostBuild: MachineState.currentHostBuild, firstSPI: 0, interruptCount: 0, acceptedRegisters: [],
        refusedRegisters: [], physicalTimer: false, defaultVirtualTimerOffsets: [], featureWrites: [],
        refusedValues: [],
        guestCounter: 0,
        memoryBytesWritten: 0, untouchedPagesRead: 0, guest: [], physicalCountLag: [], physicalAfterVirtual: [])
    defer { emit(report) }
    let machine: ProbeMachine
    do {
        machine = try ProbeMachine(resets: savedResets)
    } catch {
        report.failure = "cannot create the machine: \(error)"
        return false
    }
    defer { machine.finish() }
    do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let setup = Setup(firstSPI: machine.interruptController.firstSPI)
        report.firstSPI = setup.firstSPI
        report.interruptCount = machine.interruptController.layout.interruptCount
        let accepted = machine.cpus[0].acceptedRegisters
        report.acceptedRegisters = accepted.map(VirtualCPU.name(of:))
        report.refusedRegisters = VirtualCPU.savedRegisters.filter { !accepted.contains($0.register) }.map(\.name)
        report.physicalTimer = [HV_SYS_REG_CNTP_CTL_EL0, HV_SYS_REG_CNTP_CVAL_EL0].allSatisfy(accepted.contains)
        report.streamingVectorLength = VirtualCPU.streamingVectorLength
        report.featureWrites = try featureWrites(machine.cpus[0])
        report.defaultVirtualTimerOffsets = try machine.cpus.map { cpu in
            try cpu.perform {
                var offset: UInt64 = 0
                try check(hv_vcpu_get_vtimer_offset(cpu.handle, &offset), "hv_vcpu_get_vtimer_offset")
                return offset
            }
        }

        Setup.writeMemory(machine.ram)
        for cpu in machine.cpus {
            _ = cpu.powerOn(entry: GuestProgram.code, context: 0, generation: machine.resets)
            guard waitUntil(seconds: 5, { cpu.isPoweredOn }) else {
                report.failure = "vCPU \(cpu.index) did not power on"
                return false
            }
            report.refusedValues += try cpu.perform { try Setup.setRegisters(of: cpu) }
        }
        try setup.setDistributor(machine.interruptController.layout)
        machine.release()
        let isRunning = waitUntil(seconds: 5) {
            machine.device.reports.allSatisfy { $0.state == GuestProgram.running } || machine.failureReason != nil
        }
        machine.hold()
        report.guest = machine.device.reports
        report.physicalCountLag = physicalCountLag(report.guest)
        report.physicalAfterVirtual = physicalAfterVirtual(report.guest)
        guard isRunning, machine.failureReason == nil else {
            report.failure = machine.failureReason ?? "the guest did not start on every vCPU"
            return false
        }

        let saved = try machine.processors.save(
            host: try ProcessorIdentity.host(midr: machine.cpus[0].midr, features: [:]))
        report.guestCounter = machine.guestCounter
        report.gicDataBytes = saved.interruptController.data?.count
        let state = MachineState(
            savedAt: .now, hostBuild: MachineState.currentHostBuild, processor: saved.processor,
            guestCounter: report.guestCounter, resets: machine.resets, interruptController: saved.interruptController,
            cpus: saved.cpus)
        try state.write(to: folder.appending(path: "machine.plist"))
        report.memoryBytesWritten = try MemoryImage.write(machine.ram, to: folder.appending(path: "memory.bin"))
        report.untouchedPagesRead = Setup.touchedCount(of: machine.ram)
        guard report.untouchedPagesRead == 0 else {
            report.failure = "the save brought \(report.untouchedPagesRead) pages it never touched into memory"
            return false
        }
        return true
    } catch {
        report.failure = String(describing: error)
        return false
    }
}

func restore(from folder: URL, preferring path: InterruptController.RestorePath) -> Bool {
    var report = RestoreReport(
        requestedPath: path.rawValue, memoryBytesRead: 0, untouchedPagesRead: 0, memoryMatches: false, mismatches: [],
        guest: [], expectedInterrupts: [], counterDrift: [], physicalCountLag: [], physicalAfterVirtual: [],
        passed: false)
    defer { emit(report) }
    let machine: ProbeMachine
    do {
        machine = try ProbeMachine(resets: 0)
    } catch {
        report.failure = "cannot create the machine: \(error)"
        return false
    }
    defer { machine.finish() }
    do {
        let setup = Setup(firstSPI: machine.interruptController.firstSPI)
        report.memoryBytesRead = try MemoryImage.read(from: folder.appending(path: "memory.bin"), into: machine.ram)
        // Before memoryMatches, which reads every page.
        report.untouchedPagesRead = Setup.touchedCount(of: machine.ram)
        report.memoryMatches = Setup.memoryMatches(machine.ram)
        let state = try MachineState.read(from: folder.appending(path: "machine.plist"))
        let host = MachineState.Host(
            processor: try ProcessorIdentity.host(
                midr: machine.cpus[0].midr, features: try machine.processors.features()),
            cpuCount: machine.cpus.count,
            interrupts: machine.interruptController.layout, streamingVectorLength: VirtualCPU.streamingVectorLength,
            systemRegisters: Set(machine.cpus[0].acceptedRegisters.map { UInt32($0.rawValue) }))

        let offset = machine.gate.continueCounter(from: state.guestCounter)
        let used = try machine.processors.restore(
            state, on: host, counterOffset: offset, preferring: path)
        report.usedPath = used.rawValue
        let restored = try machine.processors.save(host: host.processor)
        report.mismatches = Comparison.mismatches(state, restored, atReset: machine.resets)
        if let data = state.interruptController.data {
            report.gicDataRestored = restored.interruptController.data == data
        }

        report.expectedInterrupts = [
            [UInt64(setup.pendingSPI), UInt64(Setup.timerInterrupt), UInt64(Setup.physicalTimerInterrupt)],
            [UInt64(Setup.pendingSGI), UInt64(Setup.timerInterrupt), UInt64(Setup.physicalTimerInterrupt)],
        ]
        let released = mach_absolute_time()
        machine.release()
        _ = waitUntil(seconds: 10) {
            machine.failureReason != nil
                || zip(machine.device.reports, report.expectedInterrupts).allSatisfy { slot, expected in
                    Set(expected).isSubset(of: slot.interrupts)
                }
        }
        machine.hold()
        report.guest = machine.device.reports
        report.physicalCountLag = physicalCountLag(report.guest)
        report.physicalAfterVirtual = physicalAfterVirtual(report.guest)
        report.counterDrift = report.guest.map { slot in
            let expected = state.guestCounter &+ (slot.hostTime &- released)
            return microseconds(Int64(bitPattern: slot.virtualCount &- expected)) / 1000
        }
        report.failure = machine.failureReason
        let tookInterrupts = zip(report.guest, report.expectedInterrupts).allSatisfy { slot, expected in
            Set(expected).isSubset(of: slot.interrupts) && slot.exception == nil && slot.state == GuestProgram.unmasked
        }
        let unmaskedInTime = zip(report.guest, state.cpus).allSatisfy { slot, cpu in
            slot.virtualCount >= cpu.registers[12]
        }
        report.passed =
            report.failure == nil && used == path && report.untouchedPagesRead == 0 && report.memoryMatches
            && report.mismatches.isEmpty && report.gicDataRestored != false && tookInterrupts && unmaskedInTime
            && report.counterDrift.allSatisfy { abs($0) < 50 }
            && report.physicalAfterVirtual.allSatisfy { $0 >= 0 && $0 < 10_000 }
        return report.passed
    } catch {
        report.failure = String(describing: error)
        return false
    }
}

let arguments = CommandLine.arguments
switch (arguments.count, arguments.dropFirst().first) {
case (3, "save"):
    exit(save(into: URL(filePath: arguments[2])) ? 0 : 1)
case (4, "restore"):
    guard let path = InterruptController.RestorePath(rawValue: arguments[3]) else { fallthrough }
    exit(restore(from: URL(filePath: arguments[2]), preferring: path) ? 0 : 1)
case (2, "reset"):
    exit(ResetProbe.run() ? 0 : 1)
default:
    FileHandle.standardError.write(
        Data("usage: osmates-state-probe save <folder> | restore <folder> data|registers | reset\n".utf8))
    exit(2)
}
