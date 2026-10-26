import Foundation
import Hypervisor

// What a machine's save needs of one of its vCPUs. Each call runs on the vCPU's own thread, which the machine holds out
// of the guest (ADR-0064).
protocol SavableCPU: AnyObject, Sendable {
    var index: Int { get }
    // The ID registers its guest reads.
    func savedFeatures() throws -> [String: UInt64]
    func save() throws -> (cpu: VirtualCPU.SavedState, redistributor: InterruptController.Redistributor)
    func restoreFeatures(_ features: [String: UInt64]) throws
    func restoreRedistributor(_ redistributor: InterruptController.Redistributor) throws
    func restore(_ saved: VirtualCPU.SavedState, savedAtReset resets: Int, counterOffset: UInt64) throws
}

// What a machine's save needs of its GIC.
protocol SavableInterruptController: Sendable {
    var layout: InterruptController.Layout { get }
    func capturedData() throws -> Data?
    func capturedDistributor() throws -> InterruptController.Distributor
    // Hypervisor.framework's result.
    func restore(data: Data) -> hv_return_t
    func restoreControl(_ distributor: InterruptController.Distributor) throws
    func restoreDistributor(_ distributor: InterruptController.Distributor) throws
}

extension VirtualCPU: SavableCPU {
    func savedFeatures() throws -> [String: UInt64] {
        try perform { [self] in featureRegisters() }
    }

    func save() throws -> (cpu: SavedState, redistributor: InterruptController.Redistributor) {
        try perform { [self] in (try capturedState(), try InterruptController.capturedRedistributor(of: handle)) }
    }

    func restoreFeatures(_ features: [String: UInt64]) throws {
        try perform { [self] in try restoreFeatureRegisters(features) }
    }

    func restoreRedistributor(_ redistributor: InterruptController.Redistributor) throws {
        try perform { [self] in try InterruptController.restoreRedistributor(redistributor, of: handle) }
    }

    func restore(_ saved: SavedState, savedAtReset resets: Int, counterOffset: UInt64) throws {
        try perform { [self] in try restoreState(saved, savedAtReset: resets, counterOffset: counterOffset) }
    }
}

extension InterruptController: SavableInterruptController {}

// The processors' part of a machine's saved state: the GIC and every vCPU (ADR-0064).
// The machine holds every vCPU out of the guest throughout.
struct MachineProcessors {
    let cpus: [any SavableCPU]
    let interruptController: any SavableInterruptController

    struct Saved: Equatable, Sendable {
        var processor: ProcessorIdentity
        var interruptController: InterruptController.SavedState
        var cpus: [VirtualCPU.SavedState]
    }

    // `host` gives the cache registers, which the guest reads as the host has them; the ID registers are vCPU 0's,
    // which a restore may have set to an older host's.
    func save(host: ProcessorIdentity) throws -> Saved {
        var processor = host
        processor.features = try features()
        let data = try interruptController.capturedData()
        let distributor = try interruptController.capturedDistributor()
        var states: [VirtualCPU.SavedState] = []
        var redistributors: [InterruptController.Redistributor] = []
        for cpu in cpus {
            let saved = try cpu.save()
            states.append(saved.cpu)
            redistributors.append(saved.redistributor)
        }
        return Saved(
            processor: processor,
            interruptController: InterruptController.SavedState(
                data: data, distributor: distributor, redistributors: redistributors,
                redistributorRegion: interruptController.layout.redistributorRegion),
            cpus: states)
    }

    // The ID registers vCPU 0's guest reads; in a new machine, what this host gives it.
    func features() throws -> [String: UInt64] {
        try cpus.first?.savedFeatures() ?? [:]
    }

    // Before any vCPU runs; returns how the GIC came back. Every vCPU gets the one counter offset. A state the machine
    // does not fit is refused before anything is written, but the ID registers, which only their writes check; a
    // restore that fails after them leaves a machine to discard.
    func restore(
        _ state: MachineState, on host: MachineState.Host, counterOffset: UInt64,
        preferring path: InterruptController.RestorePath = .data
    ) throws -> InterruptController.RestorePath {
        let problems = state.problems(on: host)
        guard problems.isEmpty else { throw HypervisorError.savedStateUnusable(problems.joined(separator: "; ")) }
        for cpu in cpus {
            try cpu.restoreFeatures(state.processor.features)
        }
        let used = try restoreInterruptController(state.interruptController, preferring: path)
        for cpu in cpus {
            try cpu.restore(state.cpus[cpu.index], savedAtReset: state.resets, counterOffset: counterOffset)
        }
        return used
    }

    // The framework's data when it takes it; else the registers, as hv_gic.h warns a software update may refuse it.
    private func restoreInterruptController(
        _ saved: InterruptController.SavedState, preferring path: InterruptController.RestorePath
    ) throws -> InterruptController.RestorePath {
        var refusal: hv_return_t?
        if path == .data, let data = saved.data {
            let result = interruptController.restore(data: data)
            guard result != HV_SUCCESS else { return .data }
            refusal = result
        }
        do {
            try interruptController.restoreControl(saved.distributor)
            for cpu in cpus {
                try cpu.restoreRedistributor(saved.redistributors[cpu.index])
            }
            try interruptController.restoreDistributor(saved.distributor)
        } catch {
            let data = refusal.map {
                "Hypervisor.framework refused the GIC's data (\(String(UInt32(bitPattern: $0), radix: 16))), and "
            }
            throw HypervisorError.savedStateUnusable("\(data ?? "")the GIC's registers did not restore: \(error)")
        }
        return .registers
    }
}
