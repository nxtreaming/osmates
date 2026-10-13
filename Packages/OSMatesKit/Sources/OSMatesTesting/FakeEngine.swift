import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

public final class FakeEngine: VirtualMachineEngine {
    private let state = Mutex<(machines: [FakeMachine], installations: [VirtualMachineSpec], failure: (any Error)?)>(
        ([], [], nil))

    private let preparation = Mutex<@Sendable (FakeGuestAgent) -> Void>({ _ in })
    private let unopenable = Mutex<Set<URL>>([])
    private let startsHeld = Mutex(false)

    public init() {}

    // Folders the workers of new machines cannot open, as when macOS denies them (ADR-0043).
    public var unopenableFolders: Set<URL> {
        get { unopenable.withLock { $0 } }
        set { unopenable.withLock { $0 = newValue } }
    }

    // New machines start and restore only once each is released with `releaseStart()`.
    public var holdsStarts: Bool {
        get { startsHeld.withLock { $0 } }
        set { startsHeld.withLock { $0 = newValue } }
    }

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
        machine.unopenableFolders = unopenableFolders
        if holdsStarts {
            machine.holdStart()
        }
        return machine
    }
}

public final class FakeMachine: RunningMachine {
    public let spec: VirtualMachineSpec
    public let sharedNetwork: NetworkLease?
    public let events: AsyncStream<MachineEvent>
    public let windowInputs: AsyncStream<InputAction>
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
        // With the size shown then: the engine forgets the pointer when the display takes another size (ADR-0044).
        var pointer: (point: DisplayPoint, width: Int, height: Int)?
        var resizes: [DisplaySpec] = []
        var deviceResults: [DisplayDeviceResult] = []
        var holdsResizes = false
        var heldResizes: [CheckedContinuation<Void, Never>] = []
        var holdsInput = false
        var heldInput: [CheckedContinuation<Void, Never>] = []
        var holdsStart = false
        var heldStart: CheckedContinuation<Void, Never>?
        var shareChanges: [[SharedFolder]] = []
        var protectedFolders: [URL] = []
        var unopenableFolders: Set<URL> = []
        var screenshotSizes: [Int?] = []
    }

    private let continuation: AsyncStream<MachineEvent>.Continuation
    private let windowInputContinuation: AsyncStream<InputAction>.Continuation
    private let state = Mutex(State())

    init(spec: VirtualMachineSpec, sharedNetwork: NetworkLease?) {
        self.spec = spec
        self.sharedNetwork = sharedNetwork
        (events, continuation) = AsyncStream.makeStream(of: MachineEvent.self)
        (windowInputs, windowInputContinuation) = AsyncStream.makeStream(of: InputAction.self)
        guest.whenPoweredOff = { [weak self] in self?.finish(with: .stopped) }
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
        windowInputContinuation.finish()
    }

    public func emit(_ event: MachineEvent) {
        continuation.yield(event)
    }

    public func windowInput(_ action: InputAction) {
        windowInputContinuation.yield(action)
    }

    public var isRunning: Bool {
        get async { state.withLock { $0.running } }
    }

    public func start() async throws {
        await waitForStart()
        state.withLock { $0.running = true }
    }

    public func restore(from savedState: URL) async throws {
        await waitForStart()
        state.withLock { state in
            state.running = true
            state.restoredFrom = savedState
        }
    }

    public var restoredFrom: URL? {
        state.withLock { $0.restoredFrom }
    }

    // Start and restore wait, as a restore from a saved state takes its time, until released.
    public func holdStart() {
        state.withLock { $0.holdsStart = true }
    }

    public func releaseStart() {
        let held = state.withLock { state in
            state.holdsStart = false
            defer { state.heldStart = nil }
            return state.heldStart
        }
        held?.resume()
    }

    private func waitForStart() async {
        await withCheckedContinuation { continuation in
            let holds = state.withLock { state in
                if state.holdsStart {
                    state.heldStart = continuation
                }
                return state.holdsStart
            }
            if !holds {
                continuation.resume()
            }
        }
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

    public var screenshotSizes: [Int?] {
        state.withLock { $0.screenshotSizes }
    }

    public func screenshot(maxPixelSize: Int?) async throws -> Screenshot {
        state.withLock { $0.screenshotSizes.append(maxPixelSize) }
        let display = try currentDisplay()
        let size: (width: Int, height: Int) =
            maxPixelSize.map { MachineThumbnail.fitted(width: display.width, height: display.height, maxPixelSize: $0) }
            ?? (display.width, display.height)
        return Screenshot(png: Data(), width: size.width, height: size.height, frame: display.frame)
    }

    public func displayState() async throws -> DisplayState {
        try currentDisplay()
    }

    // What the guest last had Windows show, or the spec's display.
    private func currentDisplay() throws -> DisplayState {
        let shown = try shownSize()
        let (frame, pointer) = state.withLock { ($0.frame, $0.pointer) }
        let placed = pointer.flatMap { $0.width == shown.width && $0.height == shown.height ? $0.point : nil }
        return DisplayState(frame: frame, width: shown.width, height: shown.height, pointer: placed)
    }

    private func shownSize() throws -> (width: Int, height: Int) {
        guard let display = spec.display else { throw FakeMachineError.noDisplay }
        return guest.shownDisplay ?? (display.width, display.height)
    }

    // What the display device answers to the next resizes, one each; then it acknowledges.
    public var deviceResults: [DisplayDeviceResult] {
        get { state.withLock { $0.deviceResults } }
        set { state.withLock { $0.deviceResults = newValue } }
    }

    public var resizes: [DisplaySpec] {
        state.withLock { $0.resizes }
    }

    // Resizes wait, as for a driver's acknowledgement, until released.
    public func holdDisplayResizes() {
        state.withLock { $0.holdsResizes = true }
    }

    public func releaseDisplayResizes() {
        let held = state.withLock { state in
            state.holdsResizes = false
            defer { state.heldResizes = [] }
            return state.heldResizes
        }
        for resize in held {
            resize.resume()
        }
    }

    public func resizeDisplay(to display: DisplaySpec) async throws -> DisplayDeviceResult {
        guard spec.display != nil else { throw FakeMachineError.noDisplay }
        state.withLock { $0.resizes.append(display) }
        await withCheckedContinuation { continuation in
            let holds = state.withLock { state in
                if state.holdsResizes {
                    state.heldResizes.append(continuation)
                }
                return state.holdsResizes
            }
            if !holds {
                continuation.resume()
            }
        }
        return state.withLock { state in
            state.deviceResults.isEmpty ? .acknowledged : state.deviceResults.removeFirst()
        }
    }

    // The screen changes with every input and at no other time.
    public func waitForDisplay(_ condition: DisplayCondition, timeout: Duration) async throws -> DisplayWait {
        let current = try currentDisplay()
        switch condition {
        case .changed(let frame): return DisplayWait(state: current, isSatisfied: current.frame > frame)
        case .stable: return DisplayWait(state: current, isSatisfied: true)
        }
    }

    // Input does its actions and then waits, as for a guest slow to take its reports, until released.
    public func holdInput() {
        state.withLock { $0.holdsInput = true }
    }

    public func releaseInput() {
        let held = state.withLock { state in
            state.holdsInput = false
            defer { state.heldInput = [] }
            return state.heldInput
        }
        for input in held {
            input.resume()
        }
    }

    // Takes its time between actions, as a machine's devices do.
    public func perform(_ actions: [InputAction]) async throws {
        guard spec.display != nil else { throw FakeMachineError.noDisplay }
        for action in actions {
            let shown = try shownSize()
            state.withLock { state in
                state.performed.append(action)
                if let point = action.points.last {
                    state.pointer = (point, shown.width, shown.height)
                }
            }
            await Task.yield()
        }
        await withCheckedContinuation { continuation in
            let holds = state.withLock { state in
                if state.holdsInput {
                    state.heldInput.append(continuation)
                }
                return state.holdsInput
            }
            if !holds {
                continuation.resume()
            }
        }
        state.withLock { $0.frame += 1 }
    }
}

extension FakeMachine {
    // Each list of shares the machine was given, in order.
    public var shareChanges: [[SharedFolder]] {
        state.withLock { $0.shareChanges }
    }

    // The folders the last change kept shares out of.
    public var protectedFolders: [URL] {
        state.withLock { $0.protectedFolders }
    }

    // Folders the worker cannot open, as when macOS denies it the folder.
    public var unopenableFolders: Set<URL> {
        get { state.withLock { $0.unopenableFolders } }
        set { state.withLock { $0.unopenableFolders = newValue } }
    }

    public func setShares(_ shares: [SharedFolder], outside protected: [URL]) async throws -> [ShareStatus] {
        guard spec.boot.engine == .hypervisor else { throw FakeMachineError.noShares }
        return state.withLock { state in
            state.shareChanges.append(shares)
            state.protectedFolders = protected
            return shares.map { share in
                ShareStatus(
                    share: share,
                    problem: state.unopenableFolders.contains(share.folder) ? "the worker cannot open it" : nil)
            }
        }
    }
}

public enum FakeMachineError: Error {
    case noDisplay
    case connectionRefused
    case noShares
}
