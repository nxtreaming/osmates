import Foundation
import OSMatesDomain

/// Runs the one virtual machine a worker was launched for, and reports every state change to the supervisor.
/// Runs inside a worker.
public actor VirtualMachineRunner {
    private let id: VirtualMachineID
    private let worker: Int32
    private let coordinator: any WorkerCoordinator
    private let engine: any VirtualMachineEngine
    private let retryDelays: [Duration]

    private var machine: (any RunningMachine)?
    private var assignment: MachineAssignment?
    /// The state last reported, which a restarted supervisor learns on `rejoin()`.
    private var state = VirtualMachineState.starting
    private var isRejoining = false
    private var rejoinRequested = false

    /// - Parameter retryDelays: how long `rejoin()` waits before each further attempt while the supervisor cannot
    ///   be reached; the last delay repeats.
    public init(
        id: VirtualMachineID,
        worker: Int32,
        coordinator: any WorkerCoordinator,
        engine: any VirtualMachineEngine,
        retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(5), .seconds(10)]
    ) {
        self.id = id
        self.worker = worker
        self.coordinator = coordinator
        self.engine = engine
        self.retryDelays = retryDelays
    }

    /// Introduces the worker to the supervisor and returns the machine it should run.
    public func checkIn() async throws -> MachineAssignment {
        try await coordinator.checkIn(id, worker: worker, control: self)
    }

    /// Builds and starts the machine, then returns once it has stopped. Failures are reported to the
    /// supervisor rather than thrown.
    public func run(_ assignment: MachineAssignment) async {
        self.assignment = assignment
        do {
            let machine = try await engine.makeMachine(for: assignment.spec, sharedNetwork: assignment.sharedNetwork)
            self.machine = machine
            if let savedState = assignment.spec.savedState {
                try await machine.restore(from: savedState)
            } else {
                try await machine.start()
            }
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

    /// Registers the running machine again after the connection to the supervisor was interrupted, so that a
    /// restarted supervisor knows it, and moves the machine to a new shared network when the supervisor had to
    /// create one (ADR-0008). Retries until the supervisor answers or the machine stops.
    public func rejoin() async {
        rejoinRequested = true
        guard !isRejoining else { return }
        isRejoining = true
        defer { isRejoining = false }

        var failedAttempts = 0
        while rejoinRequested, let current = assignment, let machine, await machine.isRunning {
            rejoinRequested = false
            do {
                let renewed = try await coordinator.rejoin(current, state: state, worker: worker, control: self)
                if renewed.sharedNetwork != current.sharedNetwork {
                    try await machine.reconnectNetwork(to: renewed.sharedNetwork)
                    await report(state, detail: "Joined a new shared network after osmatesd restarted.")
                }
                assignment = renewed
                failedAttempts = 0
            } catch {
                rejoinRequested = true
                try? await Task.sleep(for: delay(afterFailedAttempts: failedAttempts))
                failedAttempts += 1
            }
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
        self.state = state
        // The machine keeps running when the supervisor cannot be reached. The supervisor learns the state
        // again when the worker rejoins.
        try? await coordinator.report(state, detail: detail, for: id)
    }

    private func delay(afterFailedAttempts attempts: Int) -> Duration {
        retryDelays.isEmpty ? .zero : retryDelays[min(attempts, retryDelays.count - 1)]
    }
}

extension VirtualMachineRunner: MachineControl {
    public func screenshot() async throws -> Screenshot {
        try await withRunningMachine { try await $0.screenshot() }
    }

    public func perform(_ actions: [InputAction]) async throws {
        try await withRunningMachine { try await $0.perform(actions) }
    }

    public func snapshot(into directory: URL, includingMemory: Bool) async throws {
        try await withRunningMachine { try await $0.snapshot(into: directory, includingMemory: includingMemory) }
    }

    /// Runs `body` with the running machine, and reports its failures as `ServiceError`s, which cross processes.
    private func withRunningMachine<Result: Sendable>(
        _ body: (any RunningMachine) async throws -> Result
    ) async throws -> Result {
        guard let machine, await machine.isRunning else { throw ServiceError.workerNotReady(id) }
        do {
            return try await body(machine)
        } catch let error as ServiceError {
            throw error
        } catch {
            throw ServiceError.controlFailed(String(describing: error))
        }
    }
}
