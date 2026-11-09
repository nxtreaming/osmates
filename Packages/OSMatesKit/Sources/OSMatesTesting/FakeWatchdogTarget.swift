import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Scripted machines, their states and held time, with what the watchdog asked of them in order.
public final class FakeWatchdogTarget: WatchdogTarget, Sendable {
    public enum Action: Hashable, Sendable {
        case restart(VirtualMachineID)
        case stop(VirtualMachineID)
    }

    // What the next restart does; all but a refusal are accepted first.
    public enum Restart: Sendable {
        case runs
        case givesWay
        case refused(ServiceError)
        case startFails(ServiceError)
    }

    private struct State {
        var machines: [VirtualMachineID: MachineConfiguration] = [:]
        var states: [VirtualMachineID: VirtualMachineState] = [:]
        var held: [VirtualMachineID: Duration] = [:]
        var restart = Restart.runs
        var stopFailure: ServiceError?
        var actions: [Action] = []
        var announced: [(VirtualMachineID, VirtualMachineEvent.Kind)] = []
    }

    private let state = Mutex(State())

    public init() {}

    public func set(_ machine: MachineConfiguration, state machineState: VirtualMachineState? = .running) {
        state.withLock {
            $0.machines[machine.id] = machine
            $0.states[machine.id] = machineState
        }
    }

    public func set(_ machineState: VirtualMachineState?, of id: VirtualMachineID) {
        state.withLock { $0.states[id] = machineState }
    }

    public func hold(_ id: VirtualMachineID, for duration: Duration) {
        state.withLock { $0.held[id, default: .zero] += duration }
    }

    public func nextRestart(_ restart: Restart) {
        state.withLock { $0.restart = restart }
    }

    public func failStops(_ error: ServiceError?) {
        state.withLock { $0.stopFailure = error }
    }

    public var actions: [Action] {
        state.withLock { $0.actions }
    }

    public func announced(of id: VirtualMachineID) -> [VirtualMachineEvent.Kind] {
        state.withLock { $0.announced.filter { $0.0 == id }.map(\.1) }
    }

    public func machine(_ id: VirtualMachineID) async -> MachineConfiguration? {
        state.withLock { $0.machines[id] }
    }

    public func state(of id: VirtualMachineID) async -> VirtualMachineState? {
        state.withLock { $0.states[id] }
    }

    public func heldTime(of id: VirtualMachineID) async -> Duration {
        state.withLock { $0.held[id] ?? .zero }
    }

    public func restart(_ machine: MachineConfiguration, accepted: @escaping @Sendable () async -> Void) async throws
        -> Bool
    {
        let restart = state.withLock { state in
            state.actions.append(.restart(machine.id))
            return state.restart
        }
        if case .refused(let error) = restart {
            throw error
        }
        await accepted()
        return try state.withLock { state in
            switch restart {
            case .runs:
                state.states[machine.id] = .running
                return true
            case .givesWay, .refused:
                return false
            case .startFails(let error):
                state.states[machine.id] = .failed
                throw error
            }
        }
    }

    public func stop(_ machine: MachineConfiguration) async throws {
        try state.withLock { state in
            state.actions.append(.stop(machine.id))
            if let failure = state.stopFailure { throw failure }
            state.states[machine.id] = .stopped
        }
    }

    public func announce(_ kind: VirtualMachineEvent.Kind, for machine: MachineConfiguration) async {
        state.withLock { $0.announced.append((machine.id, kind)) }
    }
}
