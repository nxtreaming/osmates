import OSMatesApplication
import OSMatesDomain
import Synchronization

// A `WorkerCoordinator` that assigns one machine and records every check-in, rejoin and state report.
public final class FakeWorkerCoordinator: WorkerCoordinator {
    public struct Report: Equatable, Sendable {
        public var state: VirtualMachineState
        public var detail: String?
        public var pauseReason: PauseReason?
        public var shutdownWait: ShutdownWait?

        public init(
            state: VirtualMachineState, detail: String? = nil, pauseReason: PauseReason? = nil,
            shutdownWait: ShutdownWait? = nil
        ) {
            self.state = state
            self.detail = detail
            self.pauseReason = pauseReason
            self.shutdownWait = shutdownWait
        }
    }

    public struct Rejoin: Equatable, Sendable {
        public var state: VirtualMachineState
        public var worker: Int32
        public var sharedNetwork: NetworkLease?
        // The display of the worker's assignment.
        public var display: DisplaySpec?
        public var installation: MachineAssignment.Installation?
        // The agent's lease the worker showed (ADR-0077), and whether its clone is kept for the person (ADR-0085).
        public var control: MachineLease?
        public var keptForThePerson = false
    }

    // The error thrown by rejoins that `failNextRejoins(_:)` makes fail.
    public struct Unreachable: Error {}

    private struct State {
        var checkIns: [Int32] = []
        var control: (any MachineControl)?
        var rejoins: [Rejoin] = []
        var reports: [Report] = []
        var workerReports: [WorkerReport] = []
        var events: [VirtualMachineEvent.Kind] = []
        var failingRejoins = 0
        var failsRejoins = false
        var rejoinRefusal: ServiceError?
        var replacementNetwork: NetworkLease?
        var rejoinAnswer: MachineAssignment?
        var holdsReports = false
        var holdsRecords = false
        var holdsRejoins = false
        var answered: [MachineAssignment] = []
        var order: EventOrder?
    }

    private let assignment: MachineAssignment
    private let state = Mutex(State())

    public init(assignment: MachineAssignment) {
        self.assignment = assignment
    }

    public var checkIns: [Int32] {
        state.withLock { $0.checkIns }
    }

    // The control the worker handed over at its latest check-in or rejoin.
    public var control: (any MachineControl)? {
        state.withLock { $0.control }
    }

    public var rejoins: [Rejoin] {
        state.withLock { $0.rejoins }
    }

    public var reports: [Report] {
        state.withLock { $0.reports }
    }

    // Each report as the worker sent it, with its worker and network problem.
    public var workerReports: [WorkerReport] {
        state.withLock { $0.workerReports }
    }

    public var reportedStates: [VirtualMachineState] {
        reports.map(\.state)
    }

    public var events: [VirtualMachineEvent.Kind] {
        state.withLock { $0.events }
    }

    // Makes the next `count` rejoins throw, as when the supervisor cannot be reached.
    public func failNextRejoins(_ count: Int) {
        state.withLock { $0.failingRejoins = count }
    }

    // Every later rejoin throws `Unreachable`, as while no daemon runs.
    public func failRejoins() {
        state.withLock { $0.failsRejoins = true }
    }

    // Every later rejoin throws `refusal`, as a daemon that does not take the worker back.
    public func refuseRejoins(with refusal: ServiceError) {
        state.withLock { $0.rejoinRefusal = refusal }
    }

    public func acceptRejoins() {
        state.withLock { state in
            state.failsRejoins = false
            state.rejoinRefusal = nil
            state.failingRejoins = 0
        }
    }

    // The assignments the rejoins that succeeded returned.
    public var answeredRejoins: [MachineAssignment] {
        state.withLock { $0.answered }
    }

    // Makes later rejoins answer with `assignment`, as a daemon that answers from a record of its own.
    public func answerRejoins(with assignment: MachineAssignment) {
        state.withLock { $0.rejoinAnswer = assignment }
    }

    // Makes later rejoins answer with `lease`, as a restarted supervisor that created the network again does.
    public func replaceSharedNetwork(with lease: NetworkLease) {
        state.withLock { $0.replacementNetwork = lease }
    }

    public func checkIn(_ id: VirtualMachineID, worker: Int32, control: any MachineControl) async throws
        -> MachineAssignment
    {
        state.withLock { state in
            state.checkIns.append(worker)
            state.control = control
        }
        return assignment
    }

    public func rejoin(
        _ assignment: MachineAssignment,
        state: VirtualMachineState,
        worker: Int32,
        control: any MachineControl
    ) async throws -> MachineAssignment {
        self.state.withLock { recorded in
            recorded.control = control
            recorded.rejoins.append(
                Rejoin(
                    state: state, worker: worker, sharedNetwork: assignment.sharedNetwork,
                    display: assignment.spec.display, installation: assignment.installation,
                    control: assignment.control, keptForThePerson: assignment.keptForThePerson))
        }
        while holdsRejoins {
            try await Task.sleep(for: .milliseconds(10))
        }
        return try self.state.withLock { recorded in
            if let refusal = recorded.rejoinRefusal {
                throw refusal
            }
            if recorded.failsRejoins {
                throw Unreachable()
            }
            if recorded.failingRejoins > 0 {
                recorded.failingRejoins -= 1
                throw Unreachable()
            }
            var renewed = recorded.rejoinAnswer ?? assignment
            renewed.sharedNetwork = recorded.replacementNetwork ?? renewed.sharedNetwork
            recorded.answered.append(renewed)
            return renewed
        }
    }

    // While set, a rejoin is recorded and then waits, as one to a daemon that launchd has just started.
    public var holdsRejoins: Bool {
        get { state.withLock { $0.holdsRejoins } }
        set { state.withLock { $0.holdsRejoins = newValue } }
    }

    // While set, a report is recorded and then waits, as one to a supervisor that is slow to answer.
    public var holdsReports: Bool {
        get { state.withLock { $0.holdsReports } }
        set { state.withLock { $0.holdsReports = newValue } }
    }

    public func report(_ report: WorkerReport, for id: VirtualMachineID) async throws {
        state.withLock { recorded in
            recorded.reports.append(
                Report(
                    state: report.state, detail: report.detail, pauseReason: report.pauseReason,
                    shutdownWait: report.shutdownWait))
            recorded.workerReports.append(report)
        }
        while holdsReports {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private let fractions = Mutex<[Double]>([])

    public var progress: [Double] {
        fractions.withLock { $0 }
    }

    public func reportProgress(_ fraction: Double, for id: VirtualMachineID) async throws {
        fractions.withLock { $0.append(fraction) }
    }

    private let reportedSteps = Mutex<[CreationStep]>([])

    public var steps: [CreationStep] {
        reportedSteps.withLock { $0 }
    }

    public func reportStep(_ step: CreationStep, worker: Int32, for id: VirtualMachineID) async throws {
        reportedSteps.withLock { $0.append(step) }
    }

    // While set, an event is recorded and then waits, as one to a supervisor that is slow to answer.
    public var holdsRecords: Bool {
        get { state.withLock { $0.holdsRecords } }
        set { state.withLock { $0.holdsRecords = newValue } }
    }

    public func record(_ event: VirtualMachineEvent.Kind, for id: VirtualMachineID) async throws {
        let order = state.withLock { state in
            state.events.append(event)
            return state.order
        }
        order?.append("report \(event)")
        while holdsRecords {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // Where the events it hears go besides, in the order of a takeover's steps (ADR-0085).
    public func record(into order: EventOrder) {
        state.withLock { $0.order = order }
    }
}
