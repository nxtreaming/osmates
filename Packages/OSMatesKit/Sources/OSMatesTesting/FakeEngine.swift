import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

public final class FakeEngine: VirtualMachineEngine {
    private let state = Mutex<(machines: [FakeMachine], installations: [VirtualMachineSpec], failure: (any Error)?)>(
        ([], [], nil))

    private let preparation = Mutex<@Sendable (FakeGuestAgent) -> Void>({ _ in })

    public init() {}

    // Runs on each new machine's agent before the machine starts.
    public var prepareGuest: @Sendable (FakeGuestAgent) -> Void {
        get { preparation.withLock { $0 } }
        set { preparation.withLock { $0 = newValue } }
    }

    public var machines: [FakeMachine] {
        state.withLock { $0.machines }
    }

    public func fail(with error: any Error) {
        state.withLock { $0.failure = error }
    }

    public var installations: [VirtualMachineSpec] {
        state.withLock { $0.installations }
    }

    public func installMacOS(for spec: VirtualMachineSpec, progress: @escaping @Sendable (Double) -> Void) async throws
    {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            state.installations.append(spec)
        }
        progress(0.5)
        progress(1)
    }

    public func makeMachine(for spec: VirtualMachineSpec, sharedNetwork: NetworkLease?) async throws
        -> any RunningMachine
    {
        let machine = try state.withLock { state in
            if let failure = state.failure { throw failure }
            let machine = FakeMachine(spec: spec, sharedNetwork: sharedNetwork)
            state.machines.append(machine)
            return machine
        }
        prepareGuest(machine.guest)
        return machine
    }
}

public final class FakeMachine: RunningMachine {
    public let spec: VirtualMachineSpec
    public let sharedNetwork: NetworkLease?
    public let events: AsyncStream<MachineEvent>
    public let guest = FakeGuestAgent()

    private struct State {
        var running = false
        var stopRequests = 0
        var ignoresStopRequests = false
        var reconnections: [NetworkLease?] = []
        var performed: [InputAction] = []
        var restoredFrom: URL?
        var snapshots: [(directory: URL, includingMemory: Bool)] = []
        var guestAgentConnections = 0
        var refusedGuestAgentConnections = 0
        var connecting = 0
        var mostConnectingAtOnce = 0
        var frame: UInt64 = 1
    }

    private let continuation: AsyncStream<MachineEvent>.Continuation
    private let state = Mutex(State())

    init(spec: VirtualMachineSpec, sharedNetwork: NetworkLease?) {
        self.spec = spec
        self.sharedNetwork = sharedNetwork
        (events, continuation) = AsyncStream.makeStream(of: MachineEvent.self)
    }

    public var stopRequests: Int {
        state.withLock { $0.stopRequests }
    }

    public var reconnections: [NetworkLease?] {
        state.withLock { $0.reconnections }
    }

    public var performed: [InputAction] {
        state.withLock { $0.performed }
    }

    public func ignoreStopRequests() {
        state.withLock { $0.ignoresStopRequests = true }
    }

    public func finish(with event: MachineEvent) {
        state.withLock { $0.running = false }
        continuation.yield(event)
        continuation.finish()
    }

    public func emit(_ event: MachineEvent) {
        continuation.yield(event)
    }

    public var isRunning: Bool {
        get async { state.withLock { $0.running } }
    }

    public func start() async throws {
        state.withLock { $0.running = true }
    }

    public func restore(from savedState: URL) async throws {
        state.withLock { state in
            state.running = true
            state.restoredFrom = savedState
        }
    }

    public var restoredFrom: URL? {
        state.withLock { $0.restoredFrom }
    }

    public var snapshots: [(directory: URL, includingMemory: Bool)] {
        state.withLock { $0.snapshots }
    }

    public func snapshot(into directory: URL, includingMemory: Bool) async throws {
        state.withLock { $0.snapshots.append((directory, includingMemory)) }
    }

    public func requestStop() async throws {
        let ignores = state.withLock { state in
            state.stopRequests += 1
            return state.ignoresStopRequests
        }
        if !ignores {
            finish(with: .stopped)
        }
    }

    public func stop() async throws {
        finish(with: .stopped)
    }

    public var guestAgentConnections: Int {
        state.withLock { $0.guestAgentConnections }
    }

    public func refuseGuestAgentConnections(_ count: Int) {
        state.withLock { $0.refusedGuestAgentConnections = count }
    }

    public var mostGuestAgentConnectionsAtOnce: Int {
        state.withLock { $0.mostConnectingAtOnce }
    }

    // Takes a moment, as a connection and its hello do.
    public func connectGuestAgent() async throws -> GuestAgentConnection {
        try state.withLock { state in
            if state.refusedGuestAgentConnections > 0 {
                state.refusedGuestAgentConnections -= 1
                throw FakeMachineError.connectionRefused
            }
            guard guest.isReachable else { throw FakeMachineError.connectionRefused }
            state.guestAgentConnections += 1
            state.connecting += 1
            state.mostConnectingAtOnce = max(state.mostConnectingAtOnce, state.connecting)
        }
        try? await Task.sleep(for: .milliseconds(1))
        state.withLock { $0.connecting -= 1 }
        guest.reconnect()
        return GuestAgentConnection(
            identity: guest.identity, agent: guest.speaksProtocol ? guest : nil, updater: guest)
    }

    public func reconnectNetwork(to sharedNetwork: NetworkLease?) async throws {
        state.withLock { $0.reconnections.append(sharedNetwork) }
    }

    public func screenshot() async throws -> Screenshot {
        let display = try currentDisplay()
        return Screenshot(png: Data(), width: display.width, height: display.height, frame: display.frame)
    }

    public func displayState() async throws -> DisplayState {
        try currentDisplay()
    }

    private func currentDisplay() throws -> DisplayState {
        guard let display = spec.display else { throw FakeMachineError.noDisplay }
        return DisplayState(frame: state.withLock { $0.frame }, width: display.width, height: display.height)
    }

    // The screen changes with every input and at no other time.
    public func waitForDisplay(_ condition: DisplayCondition, timeout: Duration) async throws -> DisplayWait {
        let current = try currentDisplay()
        switch condition {
        case .changed(let frame): return DisplayWait(state: current, isSatisfied: current.frame > frame)
        case .stable: return DisplayWait(state: current, isSatisfied: true)
        }
    }

    // Takes its time between actions, as a machine's devices do.
    public func perform(_ actions: [InputAction]) async throws {
        guard spec.display != nil else { throw FakeMachineError.noDisplay }
        for action in actions {
            state.withLock { $0.performed.append(action) }
            await Task.yield()
        }
        state.withLock { $0.frame += 1 }
    }
}

public enum FakeMachineError: Error {
    case noDisplay
    case connectionRefused
}
