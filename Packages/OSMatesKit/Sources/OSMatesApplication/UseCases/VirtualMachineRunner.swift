import Foundation
import OSMatesDomain

public actor VirtualMachineRunner {
    public struct Timing: Sendable {
        // How long a request waits for the agent of a guest that is still booting.
        public var guestAgentWait: Duration
        // How often the guest monitor asks the agent what the screen shows, and how long it waits for an answer.
        public var heartbeatInterval: Duration
        public var heartbeatTimeout: Duration
        // An agent silent this long is lost; a guest whose agent is lost and whose screen is still this long is
        // unresponsive.
        public var agentLostAfter: Duration
        public var unresponsiveAfter: Duration

        public init(
            guestAgentWait: Duration = .seconds(60), heartbeatInterval: Duration = .seconds(2),
            heartbeatTimeout: Duration = .seconds(5), agentLostAfter: Duration = .seconds(10),
            unresponsiveAfter: Duration = .seconds(30)
        ) {
            self.guestAgentWait = guestAgentWait
            self.heartbeatInterval = heartbeatInterval
            self.heartbeatTimeout = heartbeatTimeout
            self.agentLostAfter = agentLostAfter
            self.unresponsiveAfter = unresponsiveAfter
        }
    }

    private let id: VirtualMachineID
    private let worker: Int32
    private let coordinator: any WorkerCoordinator
    private let engine: any VirtualMachineEngine
    private let retryDelays: [Duration]
    private let timing: Timing
    private let readWorkerLog: @Sendable () async throws -> String

    private var isPerformingInput = false
    private var inputWaiters: [CheckedContinuation<Void, Never>] = []
    private var machine: (any RunningMachine)?
    private var guestAgent: Task<any GuestAgent, any Error>?
    private var agentProblem: String?
    private var monitor: Task<Void, Never>?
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
        timing: Timing = Timing(),
        workerLog: @escaping @Sendable () async throws -> String = { "" }
    ) {
        self.id = id
        self.worker = worker
        self.coordinator = coordinator
        self.engine = engine
        self.retryDelays = retryDelays
        self.timing = timing
        readWorkerLog = workerLog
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
            monitor = Task { await monitorGuest() }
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
            monitor?.cancel()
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

    private func record(_ event: VirtualMachineEvent.Kind) async {
        try? await coordinator.record(event, for: id)
    }

    private func delay(afterFailedAttempts attempts: Int) -> Duration {
        retryDelays.isEmpty ? .zero : retryDelays[min(attempts, retryDelays.count - 1)]
    }

    // MARK: - Guest agent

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
        let attempt = Task { [timing] in
            try await Self.connect(to: machine, waiting: wait ?? timing.guestAgentWait)
        }
        guestAgent = attempt
        let agent: any GuestAgent
        do {
            agent = try await attempt.value
            agentProblem = nil
        } catch {
            if guestAgent == attempt {
                guestAgent = nil
            }
            agentProblem = String(describing: error)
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

    // MARK: - Guest monitor (ADR-0035)

    private struct Observation {
        var connected = false
        var session: GuestSessionState?
        var silentSince: ContinuousClock.Instant?
        var frameWhenSilent: UInt64?
        var reportedLost = false
        var reportedUnresponsive = false
    }

    private func monitorGuest() async {
        var observation = Observation()
        while !Task.isCancelled, let machine, await machine.isRunning {
            do {
                let returning = !observation.connected || observation.reportedLost
                let (session, version) = try await heartbeat(askingVersion: returning)
                if returning {
                    observation.connected = true
                    if let version {
                        await record(.agentConnected(version: version))
                    }
                }
                observation.silentSince = nil
                observation.reportedLost = false
                observation.reportedUnresponsive = false
                for event in Self.changes(from: observation.session, to: session) {
                    await record(event)
                }
                observation.session = session
            } catch {
                await noticeSilence(of: machine, in: &observation)
            }
            try? await Task.sleep(for: timing.heartbeatInterval)
        }
    }

    // The agent's version comes with the first answer after it connects, or comes back.
    private func heartbeat(askingVersion: Bool) async throws -> (GuestSessionState, String?) {
        let timeout = timing.heartbeatTimeout
        return try await withGuestAgent(waiting: .zero) { agent in
            try await Self.withTimeout(timeout) {
                (try await agent.sessionState(), askingVersion ? try await agent.info().agentVersion : nil)
            }
        }
    }

    private func noticeSilence(of machine: any RunningMachine, in observation: inout Observation) async {
        guard observation.connected else { return }
        let now = ContinuousClock.now
        let frame = try? await machine.displayState().frame
        guard let since = observation.silentSince else {
            observation.silentSince = now
            observation.frameWhenSilent = frame
            return
        }
        if !observation.reportedLost, now - since >= timing.agentLostAfter {
            observation.reportedLost = true
            await record(.agentLost)
        }
        if frame != observation.frameWhenSilent {
            observation.silentSince = now
            observation.frameWhenSilent = frame
        } else if !observation.reportedUnresponsive, now - since >= timing.unresponsiveAfter {
            observation.reportedUnresponsive = true
            await record(.guestUnresponsive)
        }
    }

    static func changes(from previous: GuestSessionState?, to current: GuestSessionState)
        -> [VirtualMachineEvent.Kind]
    {
        guard current.isGraphical else { return [] }
        var events: [VirtualMachineEvent.Kind] = []
        if current.showsLoginScreen, previous?.showsLoginScreen != true {
            events.append(.loginScreen)
        }
        if let user = current.user, !current.showsLoginScreen,
            previous?.user != user || previous?.showsLoginScreen == true
        {
            events.append(.signedIn(user: user))
        }
        if current.isLocked == true, previous?.isLocked != true {
            events.append(.locked)
        } else if current.isLocked == false, previous?.isLocked == true {
            events.append(.unlocked)
        }
        let before = Set(previous?.dialogs ?? [])
        events += current.dialogs.filter { !before.contains($0) }.map { .dialogShown($0) }
        events += (previous?.dialogs ?? []).filter { !current.dialogs.contains($0) }.map { .dialogClosed($0) }
        return events
    }

    static func withTimeout<Result: Sendable>(
        _ timeout: Duration, _ body: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        try await withThrowingTaskGroup(of: Result.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ServiceError.guestAgentUnavailable("The agent did not answer within \(timeout.formatted()).")
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }
}

extension VirtualMachineRunner: MachineControl {
    public func screenshot() async throws -> Screenshot {
        try await withRunningMachine { try await $0.screenshot() }
    }

    public func displayState() async throws -> DisplayState {
        try await withRunningMachine { try await $0.displayState() }
    }

    public func waitForDisplay(_ condition: DisplayCondition, timeout: Duration) async throws -> DisplayWait {
        try await withRunningMachine { try await $0.waitForDisplay(condition, timeout: timeout) }
    }

    // One caller's actions at a time, in the order the callers came: a click of one must not land between another's
    // shift down and shift up.
    private func takeInputTurn() async {
        guard isPerformingInput else {
            isPerformingInput = true
            return
        }
        await withCheckedContinuation { inputWaiters.append($0) }
    }

    private func passInputTurn() {
        if inputWaiters.isEmpty {
            isPerformingInput = false
        } else {
            inputWaiters.removeFirst().resume()
        }
    }

    // Pasting goes through the guest agent; everything else to the machine's keyboard and pointer.
    public func perform(_ actions: [InputAction]) async throws {
        await takeInputTurn()
        defer { passInputTurn() }
        var pending: [InputAction] = []
        for action in actions {
            guard case .paste(let text) = action else {
                pending.append(action)
                continue
            }
            if !pending.isEmpty {
                let batch = pending
                try await withRunningMachine { try await $0.perform(batch) }
                pending = []
            }
            try await withGuestAgent(waiting: Self.clockWait) { try await $0.setClipboard(text) }
            let shortcut = InputAction.press(Keystroke(.v, modifiers: [pasteModifier]))
            try await withRunningMachine { try await $0.perform([shortcut]) }
        }
        if !pending.isEmpty {
            let batch = pending
            try await withRunningMachine { try await $0.perform(batch) }
        }
    }

    private var pasteModifier: KeyModifier {
        if case .macOS = assignment?.spec.boot { .command } else { .control }
    }

    public func snapshot(into directory: URL, includingMemory: Bool) async throws -> Bool {
        // Without its memory, a snapshot lacks what the guest has not written to its disks yet.
        let isWhole = includingMemory ? true : await flushGuestDisks()
        try await withRunningMachine { try await $0.snapshot(into: directory, includingMemory: includingMemory) }
        return isWhole
    }

    private func flushGuestDisks() async -> Bool {
        do {
            try await withGuestAgent(waiting: .zero) { try await $0.flushDisks() }
            return true
        } catch {
            return false
        }
    }

    public func guest(_ request: GuestRequest) async throws -> GuestReply {
        try await withGuestAgent { agent in
            switch request {
            case .run(let command):
                return .commandResult(try await agent.run(command))
            case .startProcess(let process):
                return .process(try await agent.startProcess(process))
            case .writeInput(let process, let data, let closing, let wait):
                return .accepted(try await agent.writeInput(data, closing: closing, to: process, waiting: wait))
            case .readOutput(let process, let stream, let offset, let length, let wait):
                return .output(
                    try await agent.readOutput(stream, of: process, at: offset, length: length, waiting: wait))
            case .waitForProcess(let process, let wait):
                return .processState(try await agent.waitForProcess(process, upTo: wait))
            case .signalProcess(let process, let signal):
                try await agent.signalProcess(process, with: signal)
            case .releaseProcess(let process):
                try await agent.releaseProcess(process)
            case .readFile(let path, let offset, let length):
                return .fileChunk(try await agent.read(path, offset: offset, length: length))
            case .writeFile(let chunk):
                try await agent.write(chunk)
            case .fileStatus(let path):
                return .fileStatus(try await agent.status(ofFile: path))
            case .fileDigest(let path):
                return .fileDigest(try await agent.digest(ofFile: path))
            case .info:
                return .info(try await agent.info())
            case .sessionState:
                return .session(try await agent.sessionState())
            }
            return .done
        }
    }

    public func agentStatus() async -> GuestAgentStatus {
        guard let machine, await machine.isRunning else { return GuestAgentStatus(problem: "The machine is off.") }
        let timeout = timing.heartbeatTimeout
        do {
            return try await withGuestAgent(waiting: .zero) { agent in
                try await Self.withTimeout(timeout) {
                    GuestAgentStatus(guest: try await agent.info(), session: try await agent.sessionState())
                }
            }
        } catch {
            return GuestAgentStatus(problem: agentProblem ?? String(describing: error))
        }
    }

    public func workerLog() async throws -> String {
        try await readWorkerLog()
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
