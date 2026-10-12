import OSMatesApplication
import OSMatesDomain

// Shows why a paused machine waits in its window's subtitle (ADR-0046).
nonisolated struct StatusCoordinator: WorkerCoordinator {
    let coordinator: any WorkerCoordinator
    let showStatus: @MainActor @Sendable (String?) -> Void

    func checkIn(_ id: VirtualMachineID, worker: Int32, control: any MachineControl) async throws -> MachineAssignment {
        try await coordinator.checkIn(id, worker: worker, control: control)
    }

    func rejoin(
        _ assignment: MachineAssignment, state: VirtualMachineState, worker: Int32, control: any MachineControl
    ) async throws -> MachineAssignment {
        try await coordinator.rejoin(assignment, state: state, worker: worker, control: control)
    }

    func report(_ state: VirtualMachineState, detail: String?, for id: VirtualMachineID) async throws {
        await showStatus(state == .paused ? detail : nil)
        try await coordinator.report(state, detail: detail, for: id)
    }

    func reportProgress(_ fraction: Double, for id: VirtualMachineID) async throws {
        try await coordinator.reportProgress(fraction, for: id)
    }

    func record(_ event: VirtualMachineEvent.Kind, for id: VirtualMachineID) async throws {
        try await coordinator.record(event, for: id)
    }

    func requestChange(_ change: MachineSettingChange, for id: VirtualMachineID) async throws {
        try await coordinator.requestChange(change, for: id)
    }
}
