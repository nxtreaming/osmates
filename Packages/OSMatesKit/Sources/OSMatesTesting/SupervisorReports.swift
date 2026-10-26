import OSMatesApplication
import OSMatesDomain

extension VirtualMachineSupervisor {
    // As the machine's worker reports: the one that checked in, else the first one FakeWorkerLauncher launches.
    public func report(
        _ state: VirtualMachineState, detail: String?, pauseReason: PauseReason? = nil,
        shutdownWait: ShutdownWait? = nil, networkProblem: HostNetworkProblem? = nil, endsWorker: Bool = false,
        restoreFailure: String? = nil, for id: VirtualMachineID
    ) async throws {
        try await report(
            WorkerReport(
                state, detail: detail, pauseReason: pauseReason, shutdownWait: shutdownWait,
                networkProblem: networkProblem, worker: try await worker(of: id), endsWorker: endsWorker,
                restoreFailure: restoreFailure),
            for: id)
    }

    public func reportStep(_ step: CreationStep, for id: VirtualMachineID) async throws {
        try await reportStep(step, worker: try await worker(of: id), for: id)
    }

    private func worker(of id: VirtualMachineID) async throws -> Int32 {
        try await virtualMachines().first { $0.id == id }?.workerProcessIdentifier ?? FakeWorkerLauncher.firstWorker
    }
}
