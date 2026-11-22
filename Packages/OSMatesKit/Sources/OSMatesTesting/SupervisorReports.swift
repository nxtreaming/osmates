import OSMatesApplication
import OSMatesDomain

extension VirtualMachineSupervisor {
    // As the machine's worker reports: the one that checked in, else the first one FakeWorkerLauncher launches.
    public func report(
        _ state: VirtualMachineState, detail: String?, pauseReason: PauseReason? = nil,
        shutdownWait: ShutdownWait? = nil, startFailure: StartFailure? = nil, endsWorker: Bool = false,
        restoreFailure: String? = nil, for id: VirtualMachineID
    ) async throws {
        try await report(
            WorkerReport(
                state, detail: detail, pauseReason: pauseReason, shutdownWait: shutdownWait,
                startFailure: startFailure, worker: try await worker(of: id), endsWorker: endsWorker,
                restoreFailure: restoreFailure),
            for: id)
    }

    // As the worker of `id` answers osmatesd's stop or its forced stop: it reports the machine stopped, then exits.
    public func stopsWhenAsked(_ id: VirtualMachineID, by control: FakeMachineControl, launcher: FakeWorkerLauncher)
        async throws
    {
        let worker = try await worker(of: id)
        let stops: @Sendable () throws -> Void = { [weak self] in
            Task {
                try? await self?.report(WorkerReport(.stopped, worker: worker), for: id)
                launcher.exit(worker)
            }
        }
        control.onStop = stops
        control.onPowerOff = stops
    }

    public func reportStep(_ step: CreationStep, for id: VirtualMachineID) async throws {
        try await reportStep(step, worker: try await worker(of: id), for: id)
    }

    private func worker(of id: VirtualMachineID) async throws -> Int32 {
        try await virtualMachines().first { $0.id == id }?.workerProcessIdentifier ?? FakeWorkerLauncher.firstWorker
    }
}
