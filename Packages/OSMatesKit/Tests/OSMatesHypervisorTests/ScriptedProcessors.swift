import Foundation
import Hypervisor
import Synchronization

@testable import OSMatesHypervisor

// What a machine's save and restore asked of its vCPUs and GIC, in order.
final class ProcessorLog: Sendable {
    private let entries = Mutex<[String]>([])

    func append(_ entry: String) {
        entries.withLock { $0.append(entry) }
    }

    var all: [String] {
        entries.withLock { $0 }
    }
}

// A vCPU that hands out a saved state and records what it was asked.
final class ScriptedCPU: SavableCPU {
    let index: Int
    private let log: ProcessorLog
    private let refusesFeatures: Bool
    private let restored = Mutex<[(resets: Int, counterOffset: UInt64)]>([])

    init(index: Int, log: ProcessorLog, refusesFeatures: Bool = false) {
        self.index = index
        self.log = log
        self.refusesFeatures = refusesFeatures
    }

    // The saved reset count and the counter offset of each restore.
    var restores: [(resets: Int, counterOffset: UInt64)] {
        restored.withLock { $0 }
    }

    func savedFeatures() throws -> [String: UInt64] {
        log.append("features \(index)")
        return SavedStates.processor.features
    }

    func save() throws -> (cpu: VirtualCPU.SavedState, redistributor: InterruptController.Redistributor) {
        log.append("save \(index)")
        return (SavedStates.cpu(index), SavedStates.redistributor(index))
    }

    func restoreFeatures(_ features: [String: UInt64]) throws {
        log.append("set features \(index)")
        if refusesFeatures {
            throw HypervisorError.savedStateUnusable("Hypervisor.framework does not take ID_AA64ISAR0_EL1 back")
        }
    }

    func restoreRedistributor(_ redistributor: InterruptController.Redistributor) throws {
        log.append("redistributor \(index)")
    }

    func restore(_ saved: VirtualCPU.SavedState, savedAtReset resets: Int, counterOffset: UInt64) throws {
        log.append("restore \(index)")
        restored.withLock { $0.append((resets, counterOffset)) }
    }
}

// A GIC whose data the framework takes or refuses, and whose distributor may fail.
final class ScriptedInterruptController: SavableInterruptController {
    let layout = SavedStates.layout
    private let log: ProcessorLog
    private let dataResult: hv_return_t
    private let distributorFails: Bool

    init(log: ProcessorLog, dataResult: hv_return_t = hv_return_t(HV_SUCCESS), distributorFails: Bool = false) {
        self.log = log
        self.dataResult = dataResult
        self.distributorFails = distributorFails
    }

    func capturedData() throws -> Data? {
        log.append("data")
        return SavedStates.state().interruptController.data
    }

    func capturedDistributor() throws -> InterruptController.Distributor {
        log.append("distributor")
        return SavedStates.distributor
    }

    func restore(data: Data) -> hv_return_t {
        log.append("restore data")
        return dataResult
    }

    func restoreControl(_ distributor: InterruptController.Distributor) throws {
        log.append("control")
    }

    func restoreDistributor(_ distributor: InterruptController.Distributor) throws {
        log.append("restore distributor")
        if distributorFails {
            throw HypervisorError.call(
                "hv_gic_set_distributor_reg(GICD+0x304)", hv_return_t(truncatingIfNeeded: HV_DENIED))
        }
    }
}
