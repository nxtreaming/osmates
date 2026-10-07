import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

/// A `VirtualMachineEngine` whose machines run until a test ends them.
public final class FakeEngine: VirtualMachineEngine {
    private let state = Mutex<(machines: [FakeMachine], failure: (any Error)?)>(([], nil))

    public init() {}

    public var machines: [FakeMachine] {
        state.withLock { $0.machines }
    }

    /// Makes every later `makeMachine` throw `error`.
    public func fail(with error: any Error) {
        state.withLock { $0.failure = error }
    }

    public func makeMachine(for spec: VirtualMachineSpec, sharedNetwork: NetworkLease?) async throws
        -> any RunningMachine
    {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            let machine = FakeMachine(spec: spec, sharedNetwork: sharedNetwork)
            state.machines.append(machine)
            return machine
        }
    }
}

/// A machine that starts at once and stops when a test calls `finish(with:)` or the runner stops it.
public final class FakeMachine: RunningMachine {
    public let spec: VirtualMachineSpec
    public let sharedNetwork: NetworkLease?
    public let events: AsyncStream<MachineEvent>

    private struct State {
        var running = false
        var stopRequests = 0
        var ignoresStopRequests = false
        var reconnections: [NetworkLease?] = []
        var performed: [InputAction] = []
        var restoredFrom: URL?
        var snapshots: [(directory: URL, includingMemory: Bool)] = []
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

    /// The networks the machine was moved to with `reconnectNetwork(to:)`, in order.
    public var reconnections: [NetworkLease?] {
        state.withLock { $0.reconnections }
    }

    /// Every input action delivered to the machine, in order.
    public var performed: [InputAction] {
        state.withLock { $0.performed }
    }

    /// Makes the guest ignore `requestStop`, as a guest without ACPI support would.
    public func ignoreStopRequests() {
        state.withLock { $0.ignoresStopRequests = true }
    }

    /// Ends the machine with `event`, as the guest or the framework would.
    public func finish(with event: MachineEvent) {
        state.withLock { $0.running = false }
        continuation.yield(event)
        continuation.finish()
    }

    /// Reports a non-final event, such as a lost network.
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

    /// The saved state the machine was started from, if it was restored.
    public var restoredFrom: URL? {
        state.withLock { $0.restoredFrom }
    }

    /// The snapshots taken, in order.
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

    public func reconnectNetwork(to sharedNetwork: NetworkLease?) async throws {
        state.withLock { $0.reconnections.append(sharedNetwork) }
    }

    /// A black screenshot the size of the spec's display.
    public func screenshot() async throws -> Screenshot {
        guard let display = spec.display else { throw FakeMachineError.noDisplay }
        return Screenshot(png: Data(), width: display.width, height: display.height)
    }

    public func perform(_ actions: [InputAction]) async throws {
        guard spec.display != nil else { throw FakeMachineError.noDisplay }
        state.withLock { $0.performed.append(contentsOf: actions) }
    }
}

public enum FakeMachineError: Error {
    case noDisplay
}
