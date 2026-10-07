import OSMatesDomain

/// Runs the one virtual machine a worker was launched for, and reports every state change to the supervisor.
/// Runs inside a worker.
public actor VirtualMachineRunner {
    private let id: VirtualMachineID
    private let worker: Int32
    private let coordinator: any WorkerCoordinator
    private let engine: any VirtualMachineEngine
    private var machine: (any RunningMachine)?

    public init(
        id: VirtualMachineID,
        worker: Int32,
        coordinator: any WorkerCoordinator,
        engine: any VirtualMachineEngine
    ) {
        self.id = id
        self.worker = worker
        self.coordinator = coordinator
        self.engine = engine
    }

    /// Introduces the worker to the supervisor and returns the machine it should run.
    public func checkIn() async throws -> MachineAssignment {
        try await coordinator.checkIn(id, worker: worker)
    }

    /// Builds and starts the machine, then returns once it has stopped. Failures are reported to the
    /// supervisor rather than thrown.
    public func run(_ assignment: MachineAssignment) async {
        do {
            let machine = try await engine.makeMachine(for: assignment.spec, sharedNetwork: assignment.sharedNetwork)
            self.machine = machine
            try await machine.start()
            await report(.running)
            for await event in machine.events {
                switch event {
                case .stopped:
                    await report(.stopped)
                case .failed(let reason):
                    await report(.failed, detail: reason)
                case .networkLost(let reason):
                    await report(.running, detail: "Network connection lost: \(reason)")
                }
            }
        } catch {
            await report(.failed, detail: String(describing: error))
        }
    }

    /// Asks the guest to shut down and stops the machine if it is still running after `timeout`.
    public func shutDown(timeout: Duration = .seconds(10)) async {
        guard let machine, await machine.isRunning else { return }
        await report(.stopping)
        try? await machine.requestStop()
        let deadline = ContinuousClock.now + timeout
        while await machine.isRunning, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if await machine.isRunning {
            try? await machine.stop()
        }
        await report(.stopped)
    }

    private func report(_ state: VirtualMachineState, detail: String? = nil) async {
        // The machine keeps running when the supervisor cannot be reached; the supervisor marks it failed
        // once it notices the worker is gone, and recovery is the job of reconnection (spike S3b).
        try? await coordinator.report(state, detail: detail, for: id)
    }
}
