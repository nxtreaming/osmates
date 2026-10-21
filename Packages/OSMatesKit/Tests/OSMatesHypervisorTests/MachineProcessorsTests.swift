import Foundation
import Hypervisor
import Testing

@testable import OSMatesHypervisor

// ADR-0064: the GIC goes back through Hypervisor.framework's data, or through its registers when the framework refuses
// the data; the vCPUs, with their CPU interfaces, come after.
@Suite struct MachineProcessorsTests {
    static func processors(
        _ controller: ScriptedInterruptController, log: ProcessorLog, refusingFeatures refuser: Int? = nil
    ) -> MachineProcessors {
        MachineProcessors(
            cpus: (0..<2).map { ScriptedCPU(index: $0, log: log, refusesFeatures: $0 == refuser) },
            interruptController: controller)
    }

    @Test func savesTheGICBothWaysAndEveryVCPU() throws {
        let log = ProcessorLog()

        let saved = try Self.processors(ScriptedInterruptController(log: log), log: log)
            .save(host: SavedStates.processor)

        #expect(log.all == ["features 0", "data", "distributor", "save 0", "save 1"])
        #expect(saved.interruptController == SavedStates.state().interruptController)
        #expect(saved.cpus == [SavedStates.cpu(0), SavedStates.cpu(1)])
        #expect(saved.processor == SavedStates.processor)
    }

    @Test func restoresTheGICFromItsDataWhenTheFrameworkTakesIt() throws {
        let log = ProcessorLog()

        let path = try Self.processors(ScriptedInterruptController(log: log), log: log)
            .restore(SavedStates.state(), on: SavedStates.host(), counterOffset: 1)

        #expect(path == .data)
        #expect(log.all == ["set features 0", "set features 1", "restore data", "restore 0", "restore 1"])
    }

    @Test func restoresTheRegistersWhenTheFrameworkRefusesItsData() throws {
        let log = ProcessorLog()
        let controller = ScriptedInterruptController(log: log, dataResult: hv_return_t(truncatingIfNeeded: HV_ERROR))

        let path = try Self.processors(controller, log: log)
            .restore(SavedStates.state(), on: SavedStates.host(), counterOffset: 1)

        #expect(path == .registers)
        #expect(
            log.all == [
                "set features 0", "set features 1", "restore data", "control", "redistributor 0", "redistributor 1",
                "restore distributor", "restore 0", "restore 1",
            ])
    }

    @Test func restoresTheRegistersWhenAsked() throws {
        let log = ProcessorLog()

        let path = try Self.processors(ScriptedInterruptController(log: log), log: log)
            .restore(
                SavedStates.state(), on: SavedStates.host(), counterOffset: 1, preferring: .registers)

        #expect(path == .registers)
        #expect(!log.all.contains("restore data"))
    }

    // hv_gic_state_create may give no object.
    @Test func restoresTheRegistersWhenTheSaveHadNoData() throws {
        let log = ProcessorLog()
        var state = SavedStates.state()
        state.interruptController.data = nil

        let path = try Self.processors(ScriptedInterruptController(log: log), log: log)
            .restore(state, on: SavedStates.host(), counterOffset: 1)

        #expect(path == .registers)
        #expect(!log.all.contains("restore data"))
    }

    @Test func namesBothRefusals() {
        let log = ProcessorLog()
        let controller = ScriptedInterruptController(
            log: log, dataResult: hv_return_t(truncatingIfNeeded: HV_ERROR), distributorFails: true)

        #expect {
            _ = try Self.processors(controller, log: log)
                .restore(SavedStates.state(), on: SavedStates.host(), counterOffset: 1)
        } throws: { error in
            let text = String(describing: error)
            return text.contains("refused the GIC's data (fae94001)") && text.contains("GICD+0x304")
        }
        #expect(!log.all.contains { $0.hasPrefix("restore 0") }, "no vCPU is restored")
    }

    @Test func touchesNothingWhenTheStateDoesNotFit() {
        let log = ProcessorLog()
        var host = SavedStates.host()
        host.processor.midr += 1

        #expect(throws: HypervisorError.self) {
            _ = try Self.processors(ScriptedInterruptController(log: log), log: log)
                .restore(SavedStates.state(), on: host, counterOffset: 1)
        }
        #expect(log.all.isEmpty)
    }

    // The framework may not take an ID register back, which only writing it shows.
    @Test func touchesNoGICWhenAVCPUDoesNotTakeItsIDRegistersBack() {
        let log = ProcessorLog()

        #expect(throws: HypervisorError.self) {
            _ = try Self.processors(ScriptedInterruptController(log: log), log: log, refusingFeatures: 1)
                .restore(SavedStates.state(), on: SavedStates.host(), counterOffset: 1)
        }
        #expect(log.all == ["set features 0", "set features 1"])
    }

    // Each vCPU starts again as of the saved machine's last reset, a vCPU off with a CPU_ON's start among them.
    @Test func givesEveryVCPUTheSavedResetCount() throws {
        let log = ProcessorLog()
        let cpus = (0..<2).map { ScriptedCPU(index: $0, log: log) }
        let state = SavedStates.state()

        _ = try MachineProcessors(cpus: cpus, interruptController: ScriptedInterruptController(log: log))
            .restore(state, on: SavedStates.host(), counterOffset: 1)

        #expect(state.resets == 3)
        #expect(
            state.cpus[1].power
                == .off(start: VirtualCPU.FirmwareStart(entry: 0x4000_0000, context: 0x4100_0000, generation: 3)))
        #expect(cpus.flatMap { $0.restores.map(\.resets) } == [3, 3])
    }
}
