import Darwin
import Foundation
import Hypervisor
import Synchronization

@testable import OSMatesHypervisor

// A machine of two vCPUs, a GIC, RAM and the probe's device, held at the engine's gate.
final class ProbeMachine: MachineContext, @unchecked Sendable {
    // The properties are set before the vCPUs run.
    static let cpuCount = 2
    static let memorySize: UInt64 = 64 << 20

    let bus: MMIOBus
    let device = ProbeDevice()
    let ram: GuestMemory
    let interruptController: InterruptController
    let gate = MachineGate()
    // The guest never resets the machine: a count of its own stands for the resets a machine has had.
    private let resetCount: Atomic<Int>
    private(set) var cpus: [VirtualCPU] = []
    private let finished = DispatchGroup()
    private let failure = Mutex<String?>(nil)

    // Held from the start, so that no vCPU runs the guest before the probe lets it.
    init(resets: Int) throws {
        resetCount = Atomic(resets)
        try check(hv_vm_create(nil), "hv_vm_create")
        interruptController = try InterruptController(cpuCount: Self.cpuCount)
        guard let pointer = mmap(nil, Int(Self.memorySize), PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0),
            pointer != MAP_FAILED
        else { throw HypervisorError.call("mmap", errno) }
        ram = GuestMemory(base: MemoryMap.ram, size: Self.memorySize, pointer: pointer)
        try check(
            hv_vm_map(
                pointer, MemoryMap.ram, Int(Self.memorySize),
                hv_memory_flags_t(HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC)),
            "hv_vm_map")
        bus = MMIOBus(devices: [device])
        gate.change { holds, _ in holds.holdForSnapshot() }
        cpus = (0..<Self.cpuCount).map { VirtualCPU(index: $0, machine: self) }
        try startThreads()
    }

    private func startThreads() throws {
        let created = DispatchGroup()
        let creation = Mutex<(any Error)?>(nil)
        for cpu in cpus {
            created.enter()
            finished.enter()
            let thread = Thread { [self] in
                do {
                    try cpu.create()
                    created.leave()
                    cpu.run()
                } catch {
                    creation.withLock { $0 = error }
                    created.leave()
                }
                finished.leave()
            }
            thread.name = "vCPU \(cpu.index)"
            thread.start()
        }
        created.wait()
        if let error = creation.withLock({ $0 }) {
            stop()
            throw error
        }
    }

    var failureReason: String? {
        failure.withLock { $0 }
    }

    var resets: Int {
        resetCount.load(ordering: .sequentiallyConsistent)
    }

    // HypervisorMachine's reset, but the probe powers vCPU 0 on itself.
    func restart() throws {
        resetCount.add(1, ordering: .sequentiallyConsistent)
        while cpus.contains(where: \.isPoweredOn), !gate.isStopping {
            VirtualCPU.kick(cpus)
            Thread.sleep(forTimeInterval: 0.01)
        }
        try check(hv_gic_reset(), "hv_gic_reset")
    }

    func cpu(withAffinity mpidr: UInt64) -> VirtualCPU? {
        cpus.first { $0.mpidr & 0xFF_00FF_FFFF == mpidr }
    }

    func powerOff() {
        fail("the guest turned the machine off")
    }

    func reset() {
        fail("the guest reset the machine")
    }

    func fail(_ reason: String) {
        failure.withLock { $0 = $0 ?? reason }
        stop()
    }

    // The engine's snapshot hold: returns once no vCPU runs the guest, with the guest's counter standing still.
    func hold() {
        gate.holdForSnapshot(cpus)
    }

    func release() {
        gate.releaseSnapshot()
    }

    // The guest's virtual counter while held.
    var guestCounter: UInt64 {
        gate.read { holds, now in holds.guestTicks(at: now) }
    }

    func stop() {
        gate.stop()
        VirtualCPU.kick(cpus)
    }

    func finish() {
        stop()
        finished.wait()
        hv_vm_destroy()
    }

    var processors: MachineProcessors {
        MachineProcessors(cpus: cpus, interruptController: interruptController)
    }
}

// What the guest reports, each vCPU in its own slot, with the host's mach_absolute_time at each counter report.
final class ProbeDevice: MMIODevice, Sendable {
    let base = GuestProgram.device
    let size: UInt64 = 0x1000

    struct Slot: Codable, Sendable {
        var state: UInt64 = 0
        var virtualCount: UInt64 = 0
        var physicalCount: UInt64 = 0
        // mach_absolute_time as the guest wrote its physical count.
        var hostTime: UInt64 = 0
        var interrupts: [UInt64] = []
        var exception: UInt64?
    }

    private let slots = Mutex([Slot](repeating: Slot(), count: ProbeMachine.cpuCount))

    func read(at offset: UInt64, width: Int) -> UInt64 {
        0
    }

    func write(_ value: UInt64, at offset: UInt64, width: Int) {
        let now = mach_absolute_time()
        let index = Int(offset / GuestProgram.slotSize)
        guard index < ProbeMachine.cpuCount, let report = GuestProgram.Report(rawValue: offset % GuestProgram.slotSize)
        else { return }
        slots.withLock { slots in
            switch report {
            case .state: slots[index].state = value
            case .virtualCount: slots[index].virtualCount = value
            case .physicalCount:
                slots[index].physicalCount = value
                slots[index].hostTime = now
            case .interrupt: slots[index].interrupts.append(value)
            case .exception: slots[index].exception = value
            }
        }
    }

    var reports: [Slot] {
        slots.withLock { $0 }
    }
}
