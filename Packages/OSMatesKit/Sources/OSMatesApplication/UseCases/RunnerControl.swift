import Foundation
import OSMatesDomain

// ADR-0077 point 9 and ADR-0085.
extension VirtualMachineRunner {
    // `released`: the cut input ended and the guest's held keys went up; `done`: the whole stop ended.
    struct AgentStop {
        var input: Int?
        var error: ServiceError
        var released: Task<Void, Never>?
        var done: Task<Void, Never>
    }

    // True when the lease starts paused because the person used the window within `MachineLease.recentInput`.
    public func beginControl(_ state: ControlState) async throws -> Bool {
        let recent = lastPersonInput.map { ContinuousClock.now - $0 < .seconds(MachineLease.recentInput) } ?? false
        var state = state
        if recent {
            state.lease.pausedSince = .now
        }
        await setControl(state)
        return recent
    }

    public func showControl(_ state: ControlState?) async throws {
        await setControl(state)
    }

    public func show(agentPointer presenter: (any AgentPointerPresenter)?) {
        pointerPresenter = presenter
    }

    // The window learns of a stop only after the guest let go, so the person's input never meets the agent's.
    func setControl(_ state: ControlState?, reportingTheTouch: Bool = false) async {
        let wasDriving = control.map { !$0.isPaused } ?? false
        let drives = state.map { !$0.isPaused } ?? false
        // osmatesd deletes a clone it kept for the person once nobody sees it (ADR-0085 point 15).
        let kept = !keptForThePerson && state?.discardsOnReturn == true
        let unseen = kept ? windowClosedByThePerson : keptForThePerson && control != nil && state == nil && !windowShows
        keptForThePerson = keptForThePerson || kept
        control = state
        if wasDriving, !drives {
            stopAgent(reportingTheTouch: reportingTheTouch)
            await clipboard.sync?.observeAgent(drives: drives)
        } else {
            await clipboard.sync?.observeAgent(drives: drives)
            publish { $0.control = state }
        }
        showControlInViews()
        if wasDriving != drives {
            await noteSoundControl()
        }
        await noteVideoControl()
        if unseen {
            try? await coordinator.record(.keptCloneUnseen, for: id)
        }
    }

    // Synchronous with the change of `control`, so the input in flight takes no further step.
    private func stopAgent(reportingTheTouch: Bool) {
        let error =
            control?.lease.pausedSince.map {
                ServiceError.controlPausedByPerson(machine: machineName, since: $0, interruptedInput: true)
            } ?? ServiceError.controlEnded(machine: machineName, interruptedInput: true)
        var released: Task<Void, Never>?
        if let interrupted = agentInput {
            interrupted.task.cancel()
            if let agentStop, agentStop.input == interrupted.id {
                released = agentStop.released
            } else {
                released = Task {
                    _ = await interrupted.task.result
                    await letGoOfEverythingHeld()
                }
            }
        }
        let previous = agentStop?.done
        let done = Task {
            await previous?.value
            if let released {
                await released.value
            } else {
                await withInputTurn { await letGoOfEverythingHeld() }
            }
            if reportingTheTouch {
                try? await coordinator.record(.personTookControl, for: id)
            }
            publish { $0.control = control }
        }
        agentStop = AgentStop(input: agentInput?.id, error: error, released: released, done: done)
    }

    public func personUsedWindow() async {
        lastPersonInput = .now
        await personTookControl()
    }

    // Also Take Control: the agent stops here at once, before osmatesd hears of it.
    public func personTookControl() async {
        guard var state = control, !state.isPaused else { return }
        state.lease.pausedSince = .now
        await setControl(state, reportingTheTouch: true)
    }

    public func windowShown() {
        windowShows = true
        windowClosedByThePerson = false
    }

    // It only hides the window (ADR-0048); a clone osmatesd kept for the person goes then.
    public func personClosedWindow() async {
        windowShows = false
        windowClosedByThePerson = true
        if keptForThePerson {
            try? await coordinator.record(.keptCloneUnseen, for: id)
        }
    }

    func refuseAgentInput() throws {
        if let since = control?.lease.pausedSince {
            throw ServiceError.controlPausedByPerson(machine: machineName, since: since, interruptedInput: false)
        }
    }

    var machineName: String {
        assignment?.spec.name ?? id.description
    }

    // A cut call fails with the stop's error, not the engines' error of a cancelled task.
    func runAgentInput(_ body: @escaping @Sendable () async throws -> Void) async throws {
        let (result, stop) = try await withInputTurnWhileRunning { try await agentInputInTurn(body) }
        guard let stop else { return try result.get() }
        await stop.done.value
        if case .failure = result {
            throw stop.error
        }
    }

    private func agentInputInTurn(_ body: @escaping @Sendable () async throws -> Void) async throws -> (
        Result<Void, any Error>, AgentStop?
    ) {
        try refuseAgentInput()
        agentInputs += 1
        let input = agentInputs
        let task = Task { try await body() }
        agentInput = (input, task)
        let result = await task.result
        agentInput = nil
        guard let agentStop, agentStop.input == input else { return (result, nil) }
        await agentStop.released?.value
        return (result, agentStop)
    }

    // Bounded by a deadline that does not wait on the presenter, to keep ADR-0031's 30 seconds.
    func approach(_ cue: AgentPointerCue?) async {
        guard var cue else { return }
        showAgentPointerInViews(at: cue.point, of: cue)
        guard let presenter = pointerPresenter else { return }
        let started = ContinuousClock.now
        approaches.removeAll { started - $0.at >= timing.approachWindow }
        let left = timing.approachBudget - approaches.reduce(.zero) { $0 + $1.took }
        cue.animated = left > .zero
        let limit = cue.animated ? min(timing.agentPointerLimit, left) : Self.placeLimit
        let shown = cue
        _ = try? await withDeadline(limit) { await presenter.approach(shown) }
        approaches.append((started, ContinuousClock.now - started))
    }

    func performed(_ cue: AgentPointerCue?) async {
        guard let cue else { return }
        showAgentPointerInViews(at: cue.pointAfter, of: cue)
        guard let presenter = pointerPresenter else { return }
        let shown = cue
        Task { await presenter.performed(shown) }
    }

    // A cue that is not animated only places the pointer.
    static let placeLimit = Duration.milliseconds(50)

    // Everything the guest holds is the agent's: the person's input reached nothing while it drove.
    private func letGoOfEverythingHeld() async {
        shortcutKeys = [:]
        _ = heldByCallers.endAll()
        guard let machine, await machine.isRunning else { return }
        await machine.releaseHeldInput()
    }
}

extension MachineAssignment {
    var controlState: ControlState? {
        control.map { ControlState($0, canUndo: canUndo, discardsOnReturn: keptForThePerson) }
    }
}
