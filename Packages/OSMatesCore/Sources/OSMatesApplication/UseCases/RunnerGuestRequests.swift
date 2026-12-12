import Foundation
import OSMatesDomain

// Requests to the guest agent, and the programs started through this worker (ADR-0071).
extension VirtualMachineRunner {
    public func guest(_ request: GuestRequest) async throws -> GuestReply {
        try refuseWithoutGuestAgent()
        if !request.continuesAProcess {
            try refuseWhilePaused()
        }
        // After the input already queued, but outside the input turn: UI Automation sends no input, and a guest that
        // stalls must not hold the person's mouse and keys.
        if case .elementAction(let action) = request {
            await withInputTurn {}
            try refuseWhilePaused()
            try await approachElement(action.ref)
        }
        if request.isRepeatable {
            return try await followUp(request)
        }
        return try await withGuestAgent(throughUpdates: true) { agent in
            do {
                return try await oneShot(request, with: agent)
            } catch ServiceError.guestAgentUnavailable(let reason) {
                throw ServiceError.guestAgentUnavailable("\(reason) \(silence())")
            }
        }
    }

    private func oneShot(_ request: GuestRequest, with agent: any GuestAgent) async throws -> GuestReply {
        switch request {
        case .signalProcess(let process, let signal):
            do {
                try await agent.signalProcess(process, with: signal)
            } catch ServiceError.noSuchGuestProcess {
                throw ServiceError.guestProcessLost(lostReason(of: process))
            }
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
        case .loginFocus(let wait):
            return .loginFocus(try await agent.loginFocus(waiting: wait))
        case .clipboardState, .readClipboard, .stageClipboard, .setClipboard:
            return try await serveClipboard(request, with: agent)
        case .accessibilityTree(let request):
            return .accessibilityTree(try await readElements(request, with: agent))
        case .elementAction(let action):
            return .elementAction(try await act(action, with: agent))
        case .startProcess, .writeInput, .readOutput, .waitForProcess, .releaseProcess:
            throw ServiceError.invalidGuestRequest("\(request) can be sent again.")
        }
        return .done
    }

    // A request about a program goes only to an agent that answers: while the agent does not, it waits up to 10 s and
    // then says what the guest does, for its follower to ask again; a reply deadline or a closed connection after the
    // send says the same (ADR-0071).
    private func followUp(_ request: GuestRequest) async throws -> GuestReply {
        let now = guestNow
        startedProcesses = startedProcesses.filter { now - $0.value.askedAt < timing.startedProcessKept }
        switch request {
        case .startProcess(let process, let id, let again):
            return .process(try await start(process, id: id, again: again))
        case .writeInput(let process, let data, let offset, let closing, let wait):
            return .taken(
                try await aboutProcess(process) {
                    try await $0.writeInput(data, at: offset, closing: closing, to: process, waiting: wait)
                })
        case .readOutput(let process, let stream, let offset, let length, let wait):
            return .output(
                try await aboutProcess(process) {
                    try await $0.readOutput(stream, of: process, at: offset, length: length, waiting: wait)
                })
        case .waitForProcess(let process, let wait):
            let state = try await aboutProcess(process) { try await $0.waitForProcess(process, upTo: wait) }
            if !state.isRunning {
                await takePendingEgress()
            }
            return .processState(state)
        case .releaseProcess(let process):
            // A program the agent no longer holds has nothing left to release.
            do {
                try await aboutProcess(process) { try await $0.releaseProcess(process) }
            } catch ServiceError.guestProcessLost {}
            startedProcesses[process] = nil
            return .done
        default:
            throw ServiceError.invalidGuestRequest("\(request) is sent once.")
        }
    }

    private func aboutProcess<Result: Sendable>(
        _ process: String, _ body: (any GuestAgent) async throws -> Result
    ) async throws -> Result {
        startedProcesses[process]?.askedAt = guestNow
        do {
            return try await withAnsweringAgent(isAboutAProgram: true, body)
        } catch ServiceError.noSuchGuestProcess {
            throw ServiceError.guestProcessLost(lostReason(of: process))
        }
    }

    // A first start goes once. A start sent again goes as the first when the first never left this worker, and
    // otherwise asks the agent for the program the first started (ADR-0071). Only one that goes as the first is
    // refused by a hold of the host's: the other may have started a program (ADR-0073 point 2).
    private func start(_ request: GuestProcessRequest, id: String, again: Bool) async throws -> GuestProcessStart {
        if let started = startedProcesses[id] {
            startedProcesses[id]?.askedAt = guestNow
            guard started.request == request else {
                throw ServiceError.invalidGuestRequest("Program \(id) was started with another request.")
            }
            guard again else { throw ServiceError.invalidGuestRequest("Program id \(id) is in use.") }
            if let lost = started.lost { throw ServiceError.guestProcessLost(lost) }
            if let pid = started.pid { return GuestProcessStart(process: id, pid: pid) }
        }
        let isNew = startedProcesses[id] == nil
        if isNew {
            await waitForTrust()
        }
        return try await withAnsweringAgent(isAboutAProgram: false, refusingHostHolds: isNew) { agent in
            let sentBefore = startedProcesses[id] != nil
            if !sentBefore {
                startedProcesses[id] = StartedProcess(
                    request: request, connection: connections, at: .now, askedAt: guestNow)
            }
            let started: GuestProcessStart
            do {
                started = try await agent.startProcess(request, id: id, again: sentBefore)
            } catch ServiceError.noSuchGuestProcess where sentBefore {
                let reason =
                    "The guest agent does not hold \(Self.program(of: request)): the start did not reach it, failed "
                    + "with an answer that was lost, or the agent restarted since; nothing was started twice."
                startedProcesses[id]?.lost = reason
                throw ServiceError.guestProcessLost(reason)
            } catch {
                if !sentBefore, Self.isAnswer(error) {
                    startedProcesses[id] = nil
                }
                throw error
            }
            startedProcesses[id]?.pid = started.pid
            return started
        }
    }

    // An error the agent answered with, after which nothing runs under the id.
    private static func isAnswer(_ error: any Error) -> Bool {
        switch error as? ServiceError {
        case .guestAgentUnavailable?, nil: false
        default: true
        }
    }

    private static func program(of request: GuestProcessRequest) -> String {
        GuestText.printable(request.arguments.first ?? "the program")
    }

    private static func notServed(_ problem: String) -> String {
        "The guest agent serves no requests, so OSMates cannot follow the program: \(problem)"
    }

    private static func clock(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .standard)
    }

    // Why the agent no longer holds a program started through this worker.
    private func lostReason(of process: String) -> String {
        guard let started = startedProcesses[process] else {
            return "The guest agent no longer holds program \(process)."
        }
        let program = Self.program(of: started.request) + (started.pid.map { " (PID \($0))" } ?? "")
        if let restartedAt, restartedAt > started.at {
            return "The guest restarted at \(Self.clock(restartedAt)), which ended \(program)."
        }
        if connections > started.connection, let connectedAt {
            let isLinux = assignment?.spec.guestSystem == .linux
            // Virtualization.framework does not say when the guest restarts itself.
            guard assignment?.spec.boot.engine == .hypervisor else {
                let fate =
                    isLinux
                    ? "either of which ends \(program)." : "so \(program) may have ended, and no agent follows it."
                return
                    "The guest agent connected again at \(Self.clock(connectedAt)): it or the guest restarted, \(fate)"
            }
            let fate =
                isLinux
                ? "and systemd ends its programs with it, \(program) included."
                : "so \(program) may still run, but no agent follows it."
            return "The guest agent connected again at \(Self.clock(connectedAt)): it restarted, \(fate)"
        }
        return "The guest agent no longer holds \(program)."
    }

    // An agent that serves no requests loses a program it was asked about.
    private func withAnsweringAgent<Result: Sendable>(
        isAboutAProgram: Bool, refusingHostHolds: Bool = false, _ body: (any GuestAgent) async throws -> Result
    ) async throws -> Result {
        let answering = try await answeringAgent(
            within: timing.answerWait, stopped: ServiceError.guestProcessLost,
            refused: { isAboutAProgram ? .guestProcessLost(Self.notServed($0)) : .guestAgentUnavailable($0) },
            refusingHostHolds: refusingHostHolds)
        guard let answering else { throw ServiceError.guestAgentSilent(silence()) }
        do {
            return try await body(answering.agent)
        } catch ServiceError.guestAgentUnavailable {
            throw ServiceError.guestAgentSilent(silence())
        }
    }

    // The agent for the machine's tunnels once it answers, within `wait` of the guest's running time: a pause, a
    // snapshot's hold and the Mac's sleep do not count (ADR-0084, ADR-0109).
    func tunnelAgent(waiting wait: Duration = .seconds(10)) async throws -> any GuestAgent {
        let started = guestNow
        let name = machineName
        while true {
            let left = wait - guestTime(since: started)
            guard left > .zero else { throw ServiceError.guestAgentSilent(silence()) }
            let answering = try await answeringAgent(
                within: min(left, .seconds(1)), stopped: { _ in .workerNotReady(name) },
                refused: ServiceError.guestFeatureUnavailable)
            if let answering { return answering.agent }
        }
    }

    // How often a wait for an agent that answers looks at what the connection heard.
    static let answerPoll = Duration.milliseconds(250)
    public static let longestAgentWait = Duration.seconds(30)

    public func waitForAgent(upTo wait: Duration) async throws -> GuestAgentWait {
        let answering = try await answeringAgent(
            within: min(wait, Self.longestAgentWait), stopped: ServiceError.guestAgentUnavailable,
            refused: ServiceError.guestAgentUnavailable, refusingHostHolds: true)
        return GuestAgentWait(agent: answering?.identity, silence: silence())
    }

    // The agent once it answers, connecting as needed, or nil after `wait`. `stopped` and `refused` make the error for
    // a machine that stopped and for an agent that serves no requests, from their reason. With `refusingHostHolds`, a
    // hold of the host's ends the wait with its reason (ADR-0073 point 2). The wait counts the suspending clock, not the
    // guest's time: its end tells a follower that the guest is held (ADR-0071), and the Mac's sleep does not count
    // (ADR-0109).
    private func answeringAgent(
        within wait: Duration, stopped: (String) -> ServiceError,
        refused: (String) -> ServiceError, refusingHostHolds: Bool = false
    ) async throws -> (agent: any GuestAgent, identity: GuestAgentIdentity)? {
        guard let machine else { throw ServiceError.workerNotReady(machineName) }
        guard hasGuestAgent else { throw refused(GuestOperatingSystem.noGuestAgentReason) }
        let deadline = guestNow + wait
        let steps = finishedConnectSteps
        while true {
            guard await machine.isRunning else {
                throw stopped("\(assignment?.spec.name ?? id.description) has stopped.")
            }
            if refusingHostHolds, let pauseReason, pauseReason.refusesWaitsForTheGuest {
                throw ServiceError.machinePaused(machineName, pauseReason.description, reason: pauseReason)
            }
            hearAgent()
            switch agent {
            case .ready(let agent, let identity) where agent.isConnected && !isGuestHeld && isAgentAnswering:
                return (agent, identity)
            case .refused(let refusal):
                if refusal.connection?.isConnected == true || finishedConnectSteps > steps {
                    throw refused(refusal.problem.description)
                }
                startConnectStep()
            case .ready(let agent, _) where !agent.isConnected:
                startConnectStep()
            case .unavailable:
                startConnectStep()
            case .ready, .updating, .installingDrivers:
                break
            }
            let left = deadline - guestNow
            guard left > .zero else { return nil }
            await waitForAgentChange(within: min(left, Self.answerPoll))
            try Task.checkCancellation()
        }
    }
}
