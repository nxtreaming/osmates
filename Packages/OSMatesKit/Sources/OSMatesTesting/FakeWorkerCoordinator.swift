import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A `WorkerCoordinator` that assigns one machine and records every check-in, rejoin and state report.
public final class FakeWorkerCoordinator: WorkerCoordinator, ForeignWorkerLink {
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
        // The display, the run's sound and the policy it applied, of the worker's assignment.
        public var display: DisplaySpec?
        public var frameworkSound: FrameworkSound?
        public var egress: EgressPolicy?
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
        var reportDelay = Duration.zero
        var answeredReports: [Report] = []
        var answered: [MachineAssignment] = []
        var order: EventOrder?
        var announcements: [ForeignWorker] = []
        var end: (@Sendable (QuitWay) async throws -> Void)?
        var servesForeign = false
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
                    display: assignment.spec.display, frameworkSound: assignment.spec.frameworkSound,
                    egress: assignment.spec.egress, installation: assignment.installation,
                    control: assignment.control, keptForThePerson: assignment.keptForThePerson))
        }
        try await rejoinGate.pass()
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

    private let rejoinGate = FakeGate()

    // While set, a rejoin is recorded and then waits, as one to a daemon that launchd has just started.
    public var holdsRejoins: Bool {
        get { rejoinGate.isHeld }
        set { rejoinGate.isHeld = newValue }
    }

    private let reportGate = FakeGate()

    // While set, a report is recorded and then waits, as one to a supervisor that is slow to answer, or never answers.
    public var holdsReports: Bool {
        get { reportGate.isHeld }
        set { reportGate.isHeld = newValue }
    }

    // The clock its delays pass on, which tests move.
    public var clock: any Clock<Duration> {
        get { delayClock.withLock { $0 } }
        set { delayClock.withLock { $0 = newValue } }
    }

    private let delayClock = Mutex<any Clock<Duration>>(ContinuousClock())

    // How long each report waits after it is recorded before it is answered.
    public var reportDelay: Duration {
        get { state.withLock { $0.reportDelay } }
        set { state.withLock { $0.reportDelay = newValue } }
    }

    // The reports answered, in the order they were.
    public var answeredReports: [Report] {
        state.withLock { $0.answeredReports }
    }

    public func report(_ report: WorkerReport, for id: VirtualMachineID) async throws {
        let recorded = Report(
            state: report.state, detail: report.detail, pauseReason: report.pauseReason,
            shutdownWait: report.shutdownWait)
        let delay = state.withLock { state in
            state.reports.append(recorded)
            state.workerReports.append(report)
            return state.reportDelay
        }
        if delay > .zero {
            try await clock.sleep(for: delay)
        }
        try await reportGate.pass()
        state.withLock { $0.answeredReports.append(recorded) }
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

    private let reportedSetUps = Mutex<[MacOSLocale.NotSet]>([])

    public var setUps: [MacOSLocale.NotSet] {
        reportedSetUps.withLock { $0 }
    }

    public func reportSetUp(_ notSet: MacOSLocale.NotSet, worker: Int32, for id: VirtualMachineID) async throws {
        reportedSetUps.withLock { $0.append(notSet) }
    }

    private let recordGate = FakeGate()

    // While set, an event is recorded and then waits, as one to a supervisor that is slow to answer.
    public var holdsRecords: Bool {
        get { recordGate.isHeld }
        set { recordGate.isHeld = newValue }
    }

    public func record(_ event: VirtualMachineEvent.Kind, for id: VirtualMachineID) async throws {
        let order = state.withLock { state in
            state.events.append(event)
            return state.order
        }
        order?.append("report \(event)")
        try await recordGate.pass()
    }

    // The programs' requests the worker relayed, and osmatesd's answer to each (ADR-0131).
    public let guestCalls = Mutex<[GuestHostCall]>([])
    public let guestAnswer = Mutex<@Sendable (GuestHostCall) async throws -> GuestHostAnswer?>({ _ in
        GuestHostAnswer(.done, "done")
    })

    public func guestAsks(_ call: GuestHostCall, worker: Int32, for id: VirtualMachineID) async throws
        -> GuestHostAnswer?
    {
        guestCalls.withLock { $0.append(call) }
        let answer = guestAnswer.withLock { $0 }
        return try await answer(call)
    }

    // The routes osmatesd answers each gateway with, the gateways asked, and the flows admitted (ADR-0160).
    public let credentialRoutesAnswer = Mutex<CredentialRoutes?>(nil)
    public let credentialGateways = Mutex<[IPAddress]>([])
    public let admittedFlows = Mutex<[CredentialAdmitted]>([])

    public struct CredentialAdmitted: Hashable, Sendable {
        public var sourcePort: UInt16
        public var host: CredentialHost
        public var worker: Int32

        public init(sourcePort: UInt16, host: CredentialHost, worker: Int32) {
            self.sourcePort = sourcePort
            self.host = host
            self.worker = worker
        }
    }

    public func credentialRoutes(gateway: IPAddress, worker: Int32, for id: VirtualMachineID) async throws
        -> CredentialRoutes?
    {
        credentialGateways.withLock { $0.append(gateway) }
        return credentialRoutesAnswer.withLock { $0 }
    }

    public func admitCredentialFlow(sourcePort: UInt16, host: CredentialHost, worker: Int32, for id: VirtualMachineID)
        async throws
    {
        admittedFlows.withLock {
            $0.append(CredentialAdmitted(sourcePort: sourcePort, host: host, worker: worker))
        }
    }

    // The views the worker said ended, in order (ADR-0174).
    public let endedViews = Mutex<[(UUID, RemoteViewEnd)]>([])

    public func remoteViewEnded(_ view: UUID, _ end: RemoteViewEnd, worker: Int32, for id: VirtualMachineID)
        async throws
    {
        endedViews.withLock { $0.append((view, end)) }
    }

    // Where the events it hears go besides, in the order of a takeover's steps (ADR-0085).
    public func record(into order: EventOrder) {
        state.withLock { $0.order = order }
    }

    // MARK: - An osmatesd of another build (ADR-0093 point 14)

    public var announcements: [ForeignWorker] {
        state.withLock { $0.announcements }
    }

    public var servesForeign: Bool {
        state.withLock { $0.servesForeign }
    }

    // osmatesd's end, as it reaches the worker that serves it.
    public func end(_ way: QuitWay) async throws {
        guard let end = state.withLock({ $0.end }) else { throw Unreachable() }
        try await end(way)
    }

    // Announces at once and then every 10 ms, which stands for the 10 s, until the machine ends; `acceptRejoins()`
    // stands for an osmatesd of the worker's own build again.
    public func serveAsForeign(
        _ worker: @escaping @Sendable () async -> ForeignWorker, isRunning: @escaping @Sendable () async -> Bool,
        end: @escaping @Sendable (QuitWay) async throws -> Void
    ) async throws {
        state.withLock { state in
            state.end = end
            state.servesForeign = true
        }
        defer {
            state.withLock { state in
                state.end = nil
                state.servesForeign = false
            }
        }
        while await isRunning() {
            let announcement = await worker()
            let isOwnBuildAgain = state.withLock { state in
                state.announcements.append(announcement)
                return state.rejoinRefusal == nil
            }
            if isOwnBuildAgain { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        let last = await worker()
        state.withLock { $0.announcements.append(last) }
    }
}
