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

    private let continuation: AsyncStream<MachineEvent>.Continuation
    private let state = Mutex<(running: Bool, stopRequests: Int, ignoresStopRequests: Bool)>((false, 0, false))

    init(spec: VirtualMachineSpec, sharedNetwork: NetworkLease?) {
        self.spec = spec
        self.sharedNetwork = sharedNetwork
        (events, continuation) = AsyncStream.makeStream(of: MachineEvent.self)
    }

    public var stopRequests: Int {
        state.withLock { $0.stopRequests }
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
}
