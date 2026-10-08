import Foundation
import OSMatesDomain

public actor VirtualMachineRunner {
    private let id: VirtualMachineID
    private let worker: Int32
    private let coordinator: any WorkerCoordinator
    private let engine: any VirtualMachineEngine
    private let retryDelays: [Duration]
    private let guestAgentWait: Duration

    private var machine: (any RunningMachine)?
    private var guestAgent: Task<any GuestAgent, any Error>?
    private var assignment: MachineAssignment?
    // Reported again to a restarted supervisor on rejoin().
    private var state = VirtualMachineState.starting
    private var isRejoining = false
    private var rejoinRequested = false

    public init(
        id: VirtualMachineID,
        worker: Int32,
        coordinator: any WorkerCoordinator,
        engine: any VirtualMachineEngine,
        retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(5), .seconds(10)],
        guestAgentWait: Duration = .seconds(60)
    ) {
        self.id = id
        self.worker = worker
        self.coordinator = coordinator
        self.engine = engine
        self.retryDelays = retryDelays
        self.guestAgentWait = guestAgentWait
    }

    public func checkIn() async throws -> MachineAssignment {
        try await coordinator.checkIn(id, worker: worker, control: self)
    }

    public func run(_ assignment: MachineAssignment) async {
        self.assignment = assignment
        if case .macOS(let boot) = assignment.spec.boot, boot.restoreImage != nil {
            await install(assignment.spec)
            return
        }
        do {
            let machine = try await engine.makeMachine(for: assignment.spec, sharedNetwork: assignment.sharedNetwork)
            self.machine = machine
            if let savedState = assignment.spec.savedState {
                try await machine.restore(from: savedState)
                // The guest clock stood still while the machine was saved.
                Task {
                    try? await withGuestAgent(waiting: Self.clockWait) { try await $0.setClock(to: .now) }
                }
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

    public func shutDown(timeout: Duration = .seconds(30)) async {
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

    private var reportedProgress = -1

    private func install(_ spec: VirtualMachineSpec) async {
        do {
            try await engine.installMacOS(for: spec) { fraction in
                Task { await self.reportInstallation(fraction) }
            }
            await report(.stopped, detail: "macOS is installed.")
        } catch {
            await report(.failed, detail: String(describing: error))
        }
    }

    private func reportInstallation(_ fraction: Double) async {
        let percent = Int(fraction * 100)
        guard percent > reportedProgress, state == .starting else { return }
        reportedProgress = percent
        await report(.starting, detail: "Installing macOS: \(percent)%")
    }

    private func report(_ state: VirtualMachineState, detail: String? = nil) async {
        self.state = state
        // The machine keeps running when the supervisor is unreachable; rejoin() reports the state later.
        try? await coordinator.report(state, detail: detail, for: id)
    }

    private func delay(afterFailedAttempts attempts: Int) -> Duration {
        retryDelays.isEmpty ? .zero : retryDelays[min(attempts, retryDelays.count - 1)]
    }

    // A restored agent is already running, so setting the clock needs only a short wait.
    static let clockWait = Duration.seconds(10)
    static let guestAgentRetryInterval = Duration.milliseconds(500)

    private func withGuestAgent<Result: Sendable>(
        waiting wait: Duration? = nil,
        _ body: (any GuestAgent) async throws -> Result
    ) async throws -> Result {
        guard let machine, await machine.isRunning else { throw ServiceError.workerNotReady(id) }
        if let guestAgent, let agent = try? await guestAgent.value, agent.isConnected {
            return try await body(agent)
        }
        let attempt = Task { [guestAgentWait] in
            try await Self.connect(to: machine, waiting: wait ?? guestAgentWait)
        }
        guestAgent = attempt
        let agent: any GuestAgent
        do {
            agent = try await attempt.value
        } catch {
            if guestAgent == attempt {
                guestAgent = nil
            }
            throw error
        }
        return try await body(agent)
    }

    private static func connect(to machine: any RunningMachine, waiting wait: Duration) async throws -> any GuestAgent {
        let deadline = ContinuousClock.now + wait
        while true {
            do {
                return try await machine.connectGuestAgent()
            } catch {
                guard ContinuousClock.now + guestAgentRetryInterval < deadline, await machine.isRunning else {
                    throw ServiceError.guestAgentUnavailable(
                        "Nothing answered in the guest within \(wait.formatted()). Linux and Windows machines from "
                            + "the library run the agent once they have booted; a macOS guest needs OSMates Agent.pkg "
                            + "from /Volumes/My Shared Files installed once. (\(error))")
                }
                try await Task.sleep(for: guestAgentRetryInterval)
            }
        }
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

    public func run(_ command: GuestCommand) async throws -> GuestCommandResult {
        try await withGuestAgent { try await $0.run(command) }
    }

    public func readFile(_ path: String, offset: UInt64, length: Int) async throws -> GuestFileChunk {
        try await withGuestAgent { try await $0.read(path, offset: offset, length: length) }
    }

    public func writeFile(_ chunk: GuestFileWrite) async throws {
        try await withGuestAgent { try await $0.write(chunk) }
    }

    public func guestInfo() async throws -> GuestInfo {
        try await withGuestAgent { try await $0.info() }
    }

    // ServiceError is the only error type that crosses processes.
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
