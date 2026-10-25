import Foundation
import OSMatesDomain

// The agent's lease as the machine's window shows it, and the person's input that pauses it (ADR-0077 point 9).
extension VirtualMachineRunner {
    // True when the person used the window within `MachineLease.recentInput`: the lease starts paused.
    public func beginControl(_ state: ControlState) async throws -> Bool {
        let recent = lastPersonInput.map { ContinuousClock.now - $0 < .seconds(MachineLease.recentInput) } ?? false
        await setControl(state)
        return recent
    }

    public func showControl(_ state: ControlState?) async throws {
        await setControl(state)
    }

    // When the agent stops driving, what it held goes up, so that the person's pointer does not drag.
    func setControl(_ state: ControlState?) async {
        let wasDriving = control.map { !$0.isPaused } ?? false
        control = state
        if wasDriving, state.map({ !$0.isPaused }) != true {
            letGoOfCallersInputAfterTheTurn()
        }
        publish { $0.control = state }
        await clipboard.sync?.observeAgent(drives: state.map { !$0.isPaused } ?? false)
    }

    // Pauses here at once, before osmatesd hears of it; agents' input never comes this way.
    public func personUsedWindow() async {
        lastPersonInput = .now
        guard var state = control, !state.isPaused else { return }
        state.lease.pausedSince = .now
        await setControl(state)
        try? await coordinator.record(.personTookControl, for: id)
    }

    func refuseAgentInput() throws {
        if let since = control?.lease.pausedSince {
            throw ServiceError.controlPausedByPerson(since: since)
        }
    }
}
