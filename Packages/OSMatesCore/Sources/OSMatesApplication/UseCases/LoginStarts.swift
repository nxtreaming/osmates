import Foundation
import OSMatesDomain

// osmatesd's side of a login: once its own start is done, one round at a time starts the library machines set to start
// at login, one by one in name order, without a window, and tells the person of each it leaves out (ADR-0123 points 8
// to 11). Without the edition's Start at Login the round starts none and records why, with their settings kept
// (ADR-0164 point 9).
public actor LoginStarts {
    public struct Timing: Sendable {
        public var startWait: Duration
        public var retryAfter: Duration
        public var poll: Duration

        public init(
            startWait: Duration = StartAtLogin.startWait, retryAfter: Duration = StartAtLogin.retryAfter,
            poll: Duration = .milliseconds(500)
        ) {
            self.startWait = startWait
            self.retryAfter = retryAfter
            self.poll = poll
        }
    }

    private enum Attempt {
        case started
        case skipped
        // Before its worker launched, which a second try would meet again.
        case refused(Explanation)
        case notRunning(VirtualMachineStatus?)
        case stillStarting(VirtualMachineStatus)
    }

    private let supervisor: VirtualMachineSupervisor
    private let library: MachineLibrary
    private let host: HostCapacity
    private let gate: UpdateGate
    private let afterStartup: @Sendable () async -> Void
    private let timing: Timing
    private var round: Task<Void, Never>?
    private var lastStart: ContinuousClock.Instant?

    // `afterStartup` returns once osmatesd's start emptied the trash, took back workers and creations, and brought back
    // what an update marked.
    public init(
        supervisor: VirtualMachineSupervisor, library: MachineLibrary, host: HostCapacity, gate: UpdateGate,
        afterStartup: @escaping @Sendable () async -> Void, timing: Timing = Timing()
    ) {
        self.supervisor = supervisor
        self.library = library
        self.host = host
        self.gate = gate
        self.afterStartup = afterStartup
        self.timing = timing
    }

    // The login job's request, answered once taken; one during a round joins it. The round runs at user-initiated
    // priority, not at the job's background one.
    @discardableResult
    public func request() -> Task<Void, Never> {
        if let round { return round }
        let started = Task(priority: .userInitiated) {
            await runRound()
            round = nil
        }
        round = started
        return started
    }

    private func runRound() async {
        await afterStartup()
        guard await !gate.isOutdated() else { return }
        lastStart = nil
        let candidates = StartAtLogin.candidates((try? await library.machines()) ?? [])
        let entitlement = await supervisor.editions.entitlement()
        guard entitlement.allows(.startAtLogin, .keep) else {
            let refusal = ServiceError.editionRequired(.startAtLogin, entitlement).explanation
            for machine in candidates {
                await supervisor.announce(.notStartedAtLogin(refusal), for: machine)
            }
            return
        }
        var again: [MachineConfiguration] = []
        for machine in candidates {
            switch await start(machine) {
            case .started, .skipped:
                break
            case .refused(let explanation):
                await supervisor.announce(.notStartedAtLogin(explanation), for: machine)
            case .notRunning:
                again.append(machine)
            case .stillStarting(let status):
                await supervisor.announce(.notStartedAtLogin(stillStarting(status)), for: machine)
            }
        }
        guard !again.isEmpty else { return }
        if let lastStart {
            try? await Task.sleep(until: lastStart + timing.retryAfter)
        }
        for machine in again {
            switch await start(machine) {
            case .started, .skipped:
                break
            case .refused(let explanation):
                await supervisor.announce(.notStartedAtLogin(explanation), for: machine)
            case .notRunning(let status):
                await supervisor.announce(.notStartedAtLogin(Self.notRunning(machine.name, status)), for: machine)
            case .stillStarting(let status):
                await supervisor.announce(.notStartedAtLogin(stillStarting(status)), for: machine)
            }
        }
    }

    // The machine as it is now: deleted, turned off, started by someone, or marked by the update meanwhile, it is left.
    private func start(_ machine: MachineConfiguration) async -> Attempt {
        guard let current = ((try? await library.machines()) ?? []).first(where: { $0.id == machine.id }),
            !StartAtLogin.candidates([current]).isEmpty
        else { return .skipped }
        let status = try? await supervisor.virtualMachines().first { $0.id == current.id }
        if status.map({ !$0.state.isFinal }) == true {
            return .skipped
        }
        if await supervisor.runs(current) {
            return .skipped
        }
        if await library.afterUpdate(of: current) != nil {
            return .skipped
        }
        let running = await supervisor.memoryInUse()
        if StartAtLogin.leavesTheMacLittle(memory: current.memorySize, running: running, host: host.memorySize) {
            return .refused(StartAtLogin.memoryRefusal(name: current.name, running: running, host: host.memorySize))
        }
        lastStart = .now
        do {
            _ = try await supervisor.startMachine(
                named: current.name, options: StartOptions(opensWindow: false, withoutNetwork: false, queue: false))
        } catch ServiceError.alreadyRunning {
            // Another start launched it while this one waited for the machine's turn.
            return .skipped
        } catch {
            return .refused(Explanation(error))
        }
        let deadline = ContinuousClock.now + timing.startWait
        while await supervisor.isStarting(current.id), ContinuousClock.now < deadline {
            try? await Task.sleep(for: timing.poll)
        }
        let after = try? await supervisor.virtualMachines().first { $0.id == current.id }
        switch after?.state {
        case .running?, .paused?: return .started
        case .starting?: return after.map(Attempt.stillStarting) ?? .notRunning(nil)
        default: return .notRunning(after)
        }
    }

    private static func notRunning(_ name: String, _ status: VirtualMachineStatus?) -> Explanation {
        if let failure = status?.lastFailure {
            return failure
        }
        let state = status?.state.rawValue ?? "gone from the list"
        return Explanation(
            problem: "\(name) is \(state) after two starts at login" + (status?.detail.map { ": \($0)" } ?? "") + ".",
            actions: [.start(machine: name, withoutNetwork: false, queue: false)])
    }

    private func stillStarting(_ status: VirtualMachineStatus) -> Explanation {
        Explanation(
            problem: "\(status.name) is still starting \(timing.startWait.spoken) after the login started it"
                + (status.detail.map { ": \($0)" } ?? "") + ".",
            suggestion: "It goes on starting; this notice goes once it runs.", kind: .temporary)
    }
}
