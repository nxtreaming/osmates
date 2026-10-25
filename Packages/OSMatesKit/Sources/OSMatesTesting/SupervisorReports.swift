import OSMatesApplication
import OSMatesDomain

extension VirtualMachineSupervisor {
    // As the machine's worker reports: the one that checked in, else the first one FakeWorkerLauncher launches.
    public func report(
        _ state: VirtualMachineState, detail: String?, pauseReason: PauseReason? = nil,
        shutdownWait: ShutdownWait? = nil, networkProblem: HostNetworkProblem? = nil, endsWorker: Bool = false,
        for id: VirtualMachineID
    ) async throws {
        let worker =
            try await virtualMachines().first { $0.id == id }?.workerProcessIdentifier ?? FakeWorkerLauncher.firstWorker
        try await report(
            WorkerReport(
                state, detail: detail, pauseReason: pauseReason, shutdownWait: shutdownWait,
                networkProblem: networkProblem, worker: worker, endsWorker: endsWorker),
            for: id)
    }
}
