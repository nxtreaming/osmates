import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

public final class FakeEngine: VirtualMachineEngine {
    private let state = Mutex<(machines: [FakeMachine], installations: [VirtualMachineSpec], failure: (any Error)?)>(
        ([], [], nil))

    // In a struct: a Debug build re-wraps a closure that is a Mutex's whole value at each withLock.
    private let preparation = Mutex(Preparation())
    private let unopenable = Mutex<Set<URL>>([])
    private let startsHeld = Mutex(false)
    private let restoresDisplay = Mutex<DisplaySpec?>(nil)
    private let restoreFails = Mutex<(any Error)?>(nil)
    private let startFailure = Mutex<(error: any Error, staysRunning: Bool)?>(nil)
    private let saving = Mutex(MemorySaving.supported)
    private let gpuKind = Mutex<VirtioGPUKind?>(nil)
    private let hasInput = Mutex(true)

    private struct Preparation {
        var prepare: @Sendable (FakeGuestAgent) -> Void = { _ in }
    }

    public init() {}

    // Whether the Mac has a default input when new machines are made, which a run that records needs for its source
    // (ADR-0144).
    public var macHasInput: Bool {
        get { hasInput.withLock { $0 } }
        set { hasInput.withLock { $0 = newValue } }
    }

    // Whether new machines save their memory, as Virtualization.framework says of a configuration (ADR-0064).
    public var memorySaving: MemorySaving {
        get { saving.withLock { $0 } }
        set { saving.withLock { $0 = newValue } }
    }

    // The virtio GPU new machines run with; nil, as without a display (ADR-0193).
    public var virtioGPU: VirtioGPUKind? {
        get { gpuKind.withLock { $0 } }
        set { gpuKind.withLock { $0 = newValue } }
    }

    // What restores of new machines throw: `MachineRestoreFailure.notRestored` leaves the machine as it was (ADR-0079).
    public var restoreFailure: (any Error)? {
        get { restoreFails.withLock { $0 } }
        set { restoreFails.withLock { $0 = newValue } }
    }

    // What new machines show once restored, as the engine announces a restored scanout (ADR-0064).
    public var restoredDisplay: DisplaySpec? {
        get { restoresDisplay.withLock { $0 } }
        set { restoresDisplay.withLock { $0 = newValue } }
    }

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
        get { preparation.withLock { $0.prepare } }
        set { preparation.withLock { $0.prepare = newValue } }
    }

    // What each new machine's first DNS opens get (ADR-0015, amended).
    public var dnsPlan: [FakeGuestDNS.Outcome] {
        get { plannedDNS.withLock { $0 } }
        set { plannedDNS.withLock { $0 = newValue } }
    }

    private let plannedDNS = Mutex<[FakeGuestDNS.Outcome]>([])

    public var machines: [FakeMachine] {
        state.withLock { $0.machines }
    }

    public func fail(with error: any Error) {
        state.withLock { $0.failure = error }
    }

    // New machines throw `error` from their start or restore and, with `staysRunning`, still run, as a
    // Virtualization.framework machine whose start passed its limit does (ADR-0078).
    public func failStarts(with error: any Error, staysRunning: Bool) {
        startFailure.withLock { $0 = (error, staysRunning) }
    }

    public var installations: [VirtualMachineSpec] {
        state.withLock { $0.installations }
    }

    private let holds = Mutex<(installs: Bool, machines: Bool, waiting: [CheckedContinuation<Void, Never>])>(
        (false, false, []))

    // macOS installations run, after their first progress, until released, as a long installation does.
    public func holdInstallations() {
        holds.withLock { $0.installs = true }
    }

    public func releaseInstallations() {
        release { $0.installs = false }
    }

    private let making = Mutex(0)

    // The machines being made, which `holdMachines()` keeps waiting.
    public var machinesBeingMade: Int {
        making.withLock { $0 }
    }

    // Machines are made only once released, as while the engine prepares their devices.
    public func holdMachines() {
        holds.withLock { $0.machines = true }
    }

    public func releaseMachines() {
        release { $0.machines = false }
    }

    private func release(
        _ change: (inout (installs: Bool, machines: Bool, waiting: [CheckedContinuation<Void, Never>]))
            -> Void
    ) {
        let waiting = holds.withLock { holds in
            change(&holds)
            defer { holds.waiting = [] }
            return holds.waiting
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    private func pass(_ isHeld: @escaping @Sendable ((installs: Bool, machines: Bool)) -> Bool) async {
        while holds.withLock({ isHeld(($0.installs, $0.machines)) }) {
            await withCheckedContinuation { continuation in
                let waits = holds.withLock { holds in
                    guard isHeld((holds.installs, holds.machines)) else { return false }
                    holds.waiting.append(continuation)
                    return true
                }
                if !waits { continuation.resume() }
            }
        }
    }

    public func installMacOS(for spec: VirtualMachineSpec, progress: @escaping @Sendable (Double) -> Void) async throws
    {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            state.installations.append(spec)
        }
        progress(0.5)
        await pass { $0.installs }
        progress(1)
    }

    // Whether new machines' runs take discs while they run, as a Linux machine without a display that started without
    // one does not on Virtualization.framework, and how their guests treat a disc (ADR-0152).
    public var takesDiscs: Bool {
        get { discs.withLock { $0.takes } }
        set { discs.withLock { $0.takes = newValue } }
    }

    public var discGuest: FakeDiscGuest {
        get { discs.withLock { $0.guest } }
        set { discs.withLock { $0.guest = newValue } }
    }

    private let discs = Mutex<(takes: Bool, guest: FakeDiscGuest)>((true, .letsGo))
    private let madeOn = Mutex<[HostMacOS]>([])

    // The macOS each run was made for, as its assignment gave it.
    public var macOSOfRuns: [HostMacOS] {
        madeOn.withLock { $0 }
    }

    public func makeMachine(
        for spec: VirtualMachineSpec, sharedNetwork: NetworkLease?, networkPath: EgressPath, discs: MachineDiscs,
        macOS: HostMacOS
    ) async throws -> any RunningMachine {
        madeOn.withLock { $0.append(macOS) }
        making.withLock { $0 += 1 }
        await pass { $0.machines }
        making.withLock { $0 -= 1 }
        let machine = try state.withLock { state in
            if let failure = state.failure { throw failure }
            // Each run's display starts an epoch of its own (ADR-0108).
            let epoch = DisplayEpoch(rawValue: 0x10 * UInt32(state.machines.count + 1))
            let machine = FakeMachine(
                spec: spec, sharedNetwork: sharedNetwork, networkPath: networkPath, epoch: epoch)
            state.machines.append(machine)
            return machine
        }
        prepareGuest(machine.guest)
        machine.dns.plan(dnsPlan)
        if let failure = startFailure.withLock({ $0 }) {
            machine.failStart(with: failure.error, staysRunning: failure.staysRunning)
        }
        machine.unopenableFolders = unopenableFolders
        machine.restoredDisplay = restoredDisplay
        machine.restoreFailure = restoreFailure
        machine.setMemorySaving(memorySaving)
        machine.virtioGPU = virtioGPU
        machine.buildSound(macHasInput: macHasInput)
        machine.loadDiscs(discs, takes: takesDiscs, guest: discGuest)
        if holdsStarts {
            machine.holdStart()
        }
        return machine
    }
}

public final class FakeMachine: RunningMachine {
    public let spec: VirtualMachineSpec
    public let sharedNetwork: NetworkLease?
    // The path the runner chose for the run (ADR-0086).
    public let networkPath: EgressPath
    public let events: AsyncStream<MachineEvent>
    public let windowInputs: AsyncStream<WindowInput>
    public let guest = FakeGuestAgent()
    // Listens once the set-up's command was typed; its installer brings `guest` up unless `installerResult` fails.
    public let setUpGuest: FakeGuestAgent
    private let installer: FakeInstaller

    private struct State {
        var running = false
        var stopRequests = 0
        var stops = 0
        var diskWrites: UInt64? = 0
        var diskWritesLooks = 0
        var activity: MachineActivity?
        var ignoresStopRequests = false
        var failsStopRequests = false
        var reconnections: [NetworkLease?] = []
        // What the runner did with the device's attachment, in order: detach, attach, and a restore's detached resume.
        var linkSteps: [String] = []
        var performed: [InputAction] = []
        var performedWindowPointers: [WindowPointer] = []
        var restoredFrom: URL?
        var restoredDisplay: DisplaySpec?
        var restoreFailure: (any Error)?
        var snapshots: [(directory: URL, includingMemory: Bool)] = []
        var guestAgentConnections = 0
        var refusedGuestAgentConnections = 0
        var connecting = 0
        var mostConnectingAtOnce = 0
        var frame: FrameID
        // The size of the frame's epoch, and whether the display is between two sizes (ADR-0108).
        var epochSize: (width: Int, height: Int)?
        var isResizing = false
        var startsAnEpochAtEachRead = false
        var performedFrames: [FrameID?] = []
        // With the size shown then: the engine forgets the pointer when the display takes another size (ADR-0044).
        var pointer: (point: DisplayPoint, width: Int, height: Int)?
        var resizes: [DisplaySpec] = []
        // The display each resize named.
        var resizedDisplays: [Int] = []
        // The ports with a monitor once a run plugged one in or out; nil for the spec's count.
        var connected: Set<Int>?
        var guestStepMarks: [GuestStepMark] = []
        var deviceResults: [DisplayDeviceResult] = []
        var resizeHold = Hold()
        var displayStateHold = Hold()
        var inputHold = Hold()
        var startHold = Hold()
        var snapshotHold = Hold()
        var pauseHold = Hold()
        var reconnectHold = Hold()
        var attachHold = Hold()
        var failingReconnects = 0
        // Start and restore calls, and snapshots, that have yet to return.
        var starting = 0
        var snapshotting = 0
        var runsWhileHeld = false
        var failsStopsWhileStarting = false
        var stopFailure: (reason: String, throwing: Bool)?
        var refusesResumes = false
        var shareChanges: [[SharedFolder]] = []
        var steps: [String] = []
        var realTimeClockOffsets: [RealTimeClockOffset] = []
        var protectedFolders: [URL] = []
        var unopenableFolders: Set<URL> = []
        var screenshotSizes: [Int?] = []
        var pausedByPerson = false
        var heldForSleep = false
        var canHoldForSleep = true
        var hostSleepHoldDelay = Duration.zero
        var sleepHoldHold = Hold()
        var sleepHoldsUnderWay = 0
        var sleepCalls: [String] = []
        var pauses: [String] = []
        var shutdownLifts: [Duration] = []
        var refusesShutdownLifts = false
        var holdAfterLift: PauseReason?
        var eventsAtStop: [MachineEvent] = []
        // What a Virtualization.framework display shows after the end of a reconfiguration.
        var reconfigured: (width: Int, height: Int)?
        var endsReconfigurations = true
        // Why macOS draws nothing of the window, on Virtualization.framework (ADR-0071).
        var undrawn: String?
        var startFailure: (error: any Error, staysRunning: Bool)?
        // Typed characters take this each, and a cancelled task stops at the next; how many went; the releases of
        // what is held; where the order goes (ADR-0085).
        var typingInterval: Duration?
        var typed = 0
        var releases = 0
        var order: EventOrder?
        var memorySaving = MemorySaving.supported
        var virtioGPU: VirtioGPUKind?
        var suspends: [URL] = []
        var suspendFailure: (any Error)?
        var suspendHold = Hold()
        var soundSettings: [SoundSettings] = []
        var agentDrives: [Bool] = []
        var builtSound: FrameworkSound?
        var cameraSettings: [CameraSettings] = []
        // Passthrough USB devices (ADR-0191): why the run takes none, what an attach throws, what is in, in order.
        var usbRefusal: USBRefusal?
        var usbAttachFailure: (any Error)?
        var usbDetachFailure: (any Error)?
        var usbAttached: Set<UInt64> = []
        var usbSteps: [String] = []
        // The classes of the configurations macOS does not report, as the engine reads them, and the limit it holds.
        var usbOtherClasses: [UInt64: [USBClassCode]] = [:]
        var usbLimit: USBNetworkLimit?
        var videos: [FakeVideoRecording] = []
        var videoRefusal: (any Error)?
        var heldVideoStarts = 0
        var restored = RestoredMemory(
            savedAt: Date(timeIntervalSince1970: 1_790_000_000), interruptController: .frameworkState)
        var consumed = 0
        // The engine's framebuffer, which the display's state names (ADR-0114).
        var displaySource: DisplaySource?
        // Each drive's disc and whether the guest holds it, the discs it started with, and its guest (ADR-0152).
        var drives: [(disc: OpenedDisc?, isHeld: Bool)] = []
        var startDiscs = MachineDiscs()
        var takesDiscs = true
        var discGuest = FakeDiscGuest.letsGo
        var discChanges: [String] = []
        var guestEjectDelay = Duration.milliseconds(20)
        var stopsAsADiscGoesIn = false
        var preparationFailure: ServiceError?
        var preparedDiscs: [FakePreparedDisc] = []
        // A view's input as it reached the machine through its gate (ADR-0174).
        var viewInput: [InputAction] = []
        var viewFrames: [FrameID?] = []
    }

    // Calls that wait while it is on, until it is released.
    private struct Hold {
        var isOn = false
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    private let continuation: AsyncStream<MachineEvent>.Continuation
    private let windowInputContinuation: AsyncStream<WindowInput>.Continuation
    private let state: Mutex<State>
    private let videoStartGate = FakeGate()

    init(spec: VirtualMachineSpec, sharedNetwork: NetworkLease?, networkPath: EgressPath, epoch: DisplayEpoch) {
        state = Mutex(State(frame: FrameID(epoch: epoch, number: 1)))
        self.spec = spec
        self.sharedNetwork = sharedNetwork
        self.networkPath = networkPath
        let root = guest
        let installer = FakeInstaller()
        self.installer = installer
        setUpGuest = FakeGuestAgent { command in
            let result = installer.result
            if command.arguments == MacGuestTools.installArguments, result.exitCode == 0 {
                root.isReachable = true
            }
            return result
        }
        (events, continuation) = AsyncStream.makeStream(of: MachineEvent.self)
        (windowInputs, windowInputContinuation) = AsyncStream.makeStream(of: WindowInput.self)
        guest.whenPoweredOff = { [weak self] eventDelay in self?.powerOff(eventAfter: eventDelay) }
        guest.whenGuestRestarts = { [weak self] in self?.emit(.restarted(lastScreen: nil)) }
    }

    // The framebuffer the display's state names; `report` also sends the engine's report of it.
    public var displaySource: DisplaySource? {
        get { state.withLock { $0.displaySource } }
        set { state.withLock { $0.displaySource = newValue } }
    }

    public func show(_ source: DisplaySource, reporting report: Bool = true) {
        displaySource = source
        if report {
            emit(.displaySourceChanged(source))
        }
    }

    public var stopRequests: Int {
        state.withLock { $0.stopRequests }
    }

    public var reconnections: [NetworkLease?] {
        state.withLock { $0.reconnections }
    }

    public var linkSteps: [String] {
        state.withLock { $0.linkSteps }
    }

    public var performed: [InputAction] {
        state.withLock { $0.performed }
    }

    public var performedWindowPointers: [WindowPointer] {
        state.withLock { $0.performedWindowPointers }
    }

    public func ignoreStopRequests() {
        state.withLock { $0.ignoresStopRequests = true }
    }

    public func failStopRequests() {
        state.withLock { $0.failsStopRequests = true }
    }

    // The machine's end lets its discs go, as Virtualization.framework's does.
    public func finish(with event: MachineEvent) {
        state.withLock { state in
            state.running = false
            state.drives = state.drives.map { _ in (nil, false) }
            state.startDiscs.discs = state.startDiscs.discs.map { _ in nil }
            state.preparedDiscs = []
        }
        continuation.yield(event)
        continuation.finish()
        windowInputContinuation.finish()
    }

    // Off at once; the event loop hears of it after `delay`.
    private func powerOff(eventAfter delay: Duration) {
        guard delay > .zero else { return finish(with: .stopped) }
        state.withLock { $0.running = false }
        Task { [clock] in
            try? await clock.sleep(for: delay)
            finish(with: .stopped)
        }
    }

    public func emit(_ event: MachineEvent) {
        continuation.yield(event)
    }

    public func windowInput(_ input: WindowInput) {
        windowInputContinuation.yield(input)
    }

    public func windowInput(_ action: InputAction) {
        windowInput(.action(action))
    }

    public func windowInput(_ pointer: WindowPointer) {
        windowInput(.pointer(pointer))
    }

    public var isRunning: Bool {
        get async { state.withLock { $0.running || ($0.runsWhileHeld && $0.starting > 0) } }
    }

    public var canRequestStop: Bool {
        get async { state.withLock { Self.canRequestStop($0) } }
    }

    private static func canRequestStop(_ state: State) -> Bool {
        state.running && !(state.runsWhileHeld && state.snapshotting > 0)
    }

    // As Virtualization.framework's machine: it runs while it starts, restores or takes a snapshot, and refuses a
    // stop request until it is done.
    public func runWhileHeld() {
        state.withLock { $0.runsWhileHeld = true }
    }

    public func failStart(with error: any Error, staysRunning: Bool) {
        state.withLock { $0.startFailure = (error, staysRunning) }
    }

    public func start() async throws {
        state.withLock {
            $0.starting += 1
            $0.steps.append("start")
        }
        await pass(\.startHold)
        try endStart()
    }

    private func endStart(restoring savedState: URL? = nil) throws {
        let failure = state.withLock { state -> (any Error)? in
            state.starting -= 1
            guard let failure = state.startFailure else {
                state.running = true
                state.restoredFrom = savedState ?? state.restoredFrom
                return nil
            }
            state.running = failure.staysRunning
            return failure.error
        }
        if let failure { throw failure }
    }

    public func restore(
        from savedState: SavedStateFiles, detached: Bool, onceRead: @escaping @Sendable () throws -> Void
    ) async throws -> RestoredMemory {
        state.withLock {
            $0.starting += 1
            $0.steps.append("restore")
            if detached {
                $0.linkSteps.append("restore detached")
            }
        }
        await pass(\.startHold)
        if let failure = state.withLock({ state -> (any Error)? in
            guard let failure = state.restoreFailure else { return nil }
            state.starting -= 1
            return failure
        }) {
            throw failure
        }
        do {
            try onceRead()
            state.withLock { $0.consumed += 1 }
        } catch {
            state.withLock { $0.starting -= 1 }
            throw error
        }
        try endStart(restoring: savedState.url)
        if let display = restoredDisplay {
            continuation.yield(.displayChanged(display))
        }
        return state.withLock { $0.restored }
    }

    // What a restore reports, and how many restores ran `onceRead`.
    public var restored: RestoredMemory {
        get { state.withLock { $0.restored } }
        set { state.withLock { $0.restored = newValue } }
    }

    public var consumedSavedStates: Int {
        state.withLock { $0.consumed }
    }

    public var memorySaving: MemorySaving {
        get async { state.withLock { $0.memorySaving } }
    }

    public func setMemorySaving(_ saving: MemorySaving) {
        state.withLock { $0.memorySaving = saving }
    }

    // A restart of the guest keeps it; the next start of the machine is the engine's choice again.
    public var virtioGPU: VirtioGPUKind? {
        get { state.withLock { $0.virtioGPU } }
        set { state.withLock { $0.virtioGPU = newValue } }
    }

    // The folders suspends saved into.
    public var suspends: [URL] {
        state.withLock { $0.suspends }
    }

    public var suspendFailure: (any Error)? {
        get { state.withLock { $0.suspendFailure } }
        set { state.withLock { $0.suspendFailure = newValue } }
    }

    // Suspends wait, as while the machine's memory is written, until released.
    public func holdSuspends() {
        state.withLock { $0.suspendHold.isOn = true }
    }

    public func releaseSuspends() {
        release(\.suspendHold)
    }

    public static let savedBytes: UInt64 = 3 << 30

    // A failed save or commit leaves the machine running; one that commits ends it suspended. A stop during the save
    // turned the machine off, which commits nothing.
    public func suspend(into files: SavedStateFiles, commit: @escaping @Sendable (SavedMachine) throws -> Void)
        async throws -> SavedMachine
    {
        state.withLock { $0.suspends.append(files.url) }
        await pass(\.suspendHold)
        if let failure = suspendFailure {
            throw failure
        }
        if state.withLock({ !$0.running }) {
            throw FakeMachineError.stoppedDuringSave
        }
        let saved = SavedMachine(savedAt: Date(timeIntervalSince1970: 1_790_000_100), bytes: Self.savedBytes)
        try commit(saved)
        finish(with: .suspended)
        return saved
    }

    public var restoredDisplay: DisplaySpec? {
        get { state.withLock { $0.restoredDisplay } }
        set { state.withLock { $0.restoredDisplay = newValue } }
    }

    public var restoreFailure: (any Error)? {
        get { state.withLock { $0.restoreFailure } }
        set { state.withLock { $0.restoreFailure = newValue } }
    }

    public var restoredFrom: URL? {
        state.withLock { $0.restoredFrom }
    }

    // Start and restore wait, as a restore from a saved state takes its time, until released.
    public func holdStart() {
        state.withLock { $0.startHold.isOn = true }
    }

    public func releaseStart() {
        release(\.startHold)
    }

    private func pass(_ hold: WritableKeyPath<State, Hold>) async {
        await withCheckedContinuation { continuation in
            let holds = state.withLock { state in
                if state[keyPath: hold].isOn {
                    state[keyPath: hold].waiting.append(continuation)
                }
                return state[keyPath: hold].isOn
            }
            if !holds {
                continuation.resume()
            }
        }
    }

    private func release(_ hold: WritableKeyPath<State, Hold>) {
        let waiting = state.withLock { state in
            defer { state[keyPath: hold] = Hold() }
            return state[keyPath: hold].waiting
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    public var snapshots: [(directory: URL, includingMemory: Bool)] {
        state.withLock { $0.snapshots }
    }

    public func snapshot(into directory: URL, includingMemory: Bool) async throws {
        state.withLock { state in
            state.snapshots.append((directory, includingMemory))
            state.snapshotting += 1
        }
        await pass(\.snapshotHold)
        state.withLock { $0.snapshotting -= 1 }
    }

    // Snapshots wait, as while the machine's state is saved, until released.
    public func holdSnapshots() {
        state.withLock { $0.snapshotHold.isOn = true }
    }

    public func releaseSnapshots() {
        release(\.snapshotHold)
    }

    public func requestStop() async throws {
        let ignores = try state.withLock { state in
            state.stopRequests += 1
            guard !state.failsStopRequests, !state.runsWhileHeld || Self.canRequestStop(state) else {
                throw FakeMachineError.cannotRequestStop
            }
            return state.ignoresStopRequests
        }
        if !ignores {
            finish(with: .stopped)
        }
    }

    // As Virtualization.framework's machine, which stops only once it runs or is paused.
    public func failStopsWhileStarting() {
        state.withLock { $0.failsStopsWhileStarting = true }
    }

    // As Virtualization.framework's machine on a loaded host, whose process can exit before the framework hears the
    // stop: a stop turns the machine off and ends it with `reason`, and throws when `throwing`.
    public func endStops(failing reason: String, throwing: Bool) {
        state.withLock { $0.stopFailure = (reason, throwing) }
    }

    // As Virtualization.framework's machine, whose console hands over its last lines before the machine ends.
    public func emitAtStop(_ events: [MachineEvent]) {
        state.withLock { $0.eventsAtStop = events }
    }

    public func stop() async throws {
        let (failure, last) = try state.withLock { state in
            state.stops += 1
            if state.failsStopsWhileStarting, state.starting > 0 { throw FakeMachineError.cannotStop }
            return (state.stopFailure, state.eventsAtStop)
        }
        for event in last {
            continuation.yield(event)
        }
        guard let failure else { return finish(with: .stopped) }
        finish(with: .failed(failure.reason))
        if failure.throwing {
            throw FakeMachineError.cannotStop
        }
    }

    public var stops: Int {
        state.withLock { $0.stops }
    }

    public var diskWrites: UInt64? {
        get async {
            state.withLock { state in
                state.diskWritesLooks += 1
                return state.diskWrites
            }
        }
    }

    // How often the runner looked at the guest's writes, so a test knows a look came after its change.
    public var diskWritesLooks: Int {
        state.withLock { $0.diskWritesLooks }
    }

    public func setDiskWrites(_ bytes: UInt64?) {
        state.withLock { $0.diskWrites = bytes }
    }

    public var activity: MachineActivity? {
        get async { state.withLock { $0.activity } }
    }

    public func setActivity(_ activity: MachineActivity?) {
        state.withLock { $0.activity = activity }
    }

    // "pause" and "resume", as the runner asked.
    public var pauses: [String] {
        state.withLock { $0.pauses }
    }

    public var isPausedByPerson: Bool {
        state.withLock { $0.pausedByPerson }
    }

    public func pause() async throws {
        state.withLock { $0.pauses.append("pause") }
        await pass(\.pauseHold)
        state.withLock { $0.pausedByPerson = true }
        continuation.yield(.paused(.person))
    }

    // Pauses wait before the machine reports them, as Virtualization.framework's does until the guest has stopped,
    // until released.
    public func holdPauses() {
        state.withLock { $0.pauseHold.isOn = true }
    }

    public func releasePauses() {
        release(\.pauseHold)
    }

    public func refuseResumes() {
        state.withLock { $0.refusesResumes = true }
    }

    // A hold for the Mac's sleep under the person's pause is what the machine reports next (ADR-0109).
    public func resume() async throws {
        let heldForSleep = try state.withLock { state in
            guard !state.refusesResumes else { throw FakeMachineError.cannotResume }
            state.pauses.append("resume")
            state.pausedByPerson = false
            return state.heldForSleep
        }
        continuation.yield(heldForSleep ? .paused(.hostAsleep) : .resumed)
    }

    // MARK: - The Mac's sleep (ADR-0109)

    // "release during a hold" is a release asked before the hold returned.
    public var sleepCalls: [String] {
        state.withLock { $0.sleepCalls }
    }

    public var isHeldForSleep: Bool {
        state.withLock { $0.heldForSleep }
    }

    // As a Virtualization.framework machine that is still starting or restoring.
    public var canHoldForSleep: Bool {
        get { state.withLock { $0.canHoldForSleep } }
        set { state.withLock { $0.canHoldForSleep = newValue } }
    }

    // The clock its delays pass on, which tests move.
    public var clock: any Clock<Duration> {
        get { delayClock.withLock { $0 } }
        set { delayClock.withLock { $0 = newValue } }
    }

    private let delayClock = Mutex<any Clock<Duration>>(ContinuousClock())

    // How long a hold takes after the machine reported it; the wait ignores cancellation, as the vCPUs' does.
    public var hostSleepHoldDelay: Duration {
        get { state.withLock { $0.hostSleepHoldDelay } }
        set { state.withLock { $0.hostSleepHoldDelay = newValue } }
    }

    // Holds wait after the machine reported them until released, ignoring cancellation too.
    public func holdSleepHolds() {
        state.withLock { $0.sleepHoldHold.isOn = true }
    }

    public func releaseSleepHolds() {
        release(\.sleepHoldHold)
    }

    public func holdForHostSleep() async -> Bool {
        let hold = state.withLock { state -> (reports: Bool, delay: Duration)? in
            guard state.canHoldForSleep else {
                state.sleepCalls.append("denied")
                return nil
            }
            state.sleepCalls.append("hold")
            state.sleepHoldsUnderWay += 1
            defer { state.heldForSleep = true }
            return (!state.heldForSleep && !state.pausedByPerson, state.hostSleepHoldDelay)
        }
        guard let hold else { return false }
        if hold.reports {
            continuation.yield(.paused(.hostAsleep))
        }
        if hold.delay > .zero {
            await Task.detached { [clock] in try? await clock.sleep(for: hold.delay) }.value
        }
        await pass(\.sleepHoldHold)
        state.withLock { $0.sleepHoldsUnderWay -= 1 }
        return true
    }

    public func releaseHostSleep() async {
        let resumes = state.withLock { state -> Bool in
            state.sleepCalls.append(state.sleepHoldsUnderWay > 0 ? "release during a hold" : "release")
            defer { state.heldForSleep = false }
            return state.heldForSleep && !state.pausedByPerson
        }
        if resumes {
            continuation.yield(.resumed)
        }
    }

    // The limits of the lifts asked of a hold for room, in order (ADR-0073).
    public var shutdownLifts: [Duration] {
        state.withLock { $0.shutdownLifts }
    }

    // As a machine whose volume has too little room left for the guest's shutdown.
    public func refuseShutdownLifts() {
        state.withLock { $0.refusesShutdownLifts = true }
    }

    // As Virtualization.framework's machine does, pauses again for `reason` once a lift's time has passed.
    public func holdAgainAfterEachLift(for reason: PauseReason) {
        state.withLock { $0.holdAfterLift = reason }
    }

    // Lifts the hold for room and resumes; a test emits the hold's return, unless the machine holds again by itself.
    public func resumeForShutdown(within limit: Duration) async throws {
        let holdAfter = try state.withLock { state in
            state.shutdownLifts.append(limit)
            guard !state.refusesShutdownLifts else { throw FakeMachineError.cannotResume }
            state.pausedByPerson = false
            return state.holdAfterLift
        }
        continuation.yield(.resumed)
        guard let holdAfter else { return }
        Task { [continuation] in
            try? await Task.sleep(for: limit, tolerance: .zero, clock: .suspending)
            continuation.yield(.paused(holdAfter))
        }
    }

    public var guestAgentConnections: Int {
        state.withLock { $0.guestAgentConnections }
    }

    public func refuseGuestAgentConnections(_ count: Int) {
        state.withLock { $0.refusedGuestAgentConnections = count }
    }

    public var refusalsLeft: Int {
        state.withLock { $0.refusedGuestAgentConnections }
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

    // What the installer the set-up runs through the set-up agent answers.
    public var installerResult: GuestCommandResult {
        get { installer.result }
        set { installer.result = newValue }
    }

    public func connectSetUpAgent() async throws -> GuestAgentConnection {
        try state.withLock { state in
            guard state.running, state.performed.contains(.type(MacGuestTools.setUpCommand)), setUpGuest.isReachable
            else { throw FakeMachineError.connectionRefused }
        }
        setUpGuest.reconnect()
        return GuestAgentConnection(identity: setUpGuest.identity, agent: setUpGuest, updater: setUpGuest)
    }

    public func detachNetwork() async {
        state.withLock { $0.linkSteps.append("detach") }
    }

    public func leaveNetwork() async {
        state.withLock { $0.linkSteps.append("leave") }
    }

    // Recorded once it ends, as the device takes the attachment; it waits while held.
    public func attachNetwork() async {
        await pass(\.attachHold)
        state.withLock { $0.linkSteps.append("attach") }
    }

    public func holdAttaches() {
        state.withLock { $0.attachHold.isOn = true }
    }

    public func releaseAttaches() {
        release(\.attachHold)
    }

    public var heldAttaches: Int {
        state.withLock { $0.attachHold.waiting.count }
    }

    // Recorded as it is asked; it ends once released when held.
    public func reconnectNetwork(to sharedNetwork: NetworkLease?) async throws {
        let fails = state.withLock { state in
            state.reconnections.append(sharedNetwork)
            guard state.failingReconnects > 0 else { return false }
            state.failingReconnects -= 1
            return true
        }
        await pass(\.reconnectHold)
        if fails {
            throw FakeMachineError.connectionRefused
        }
    }

    // The next `count` reconnects asked from now on throw, once released when held.
    public func failNextReconnects(_ count: Int) {
        state.withLock { $0.failingReconnects = count }
    }

    public func holdReconnects() {
        state.withLock { $0.reconnectHold.isOn = true }
    }

    public func releaseReconnects() {
        release(\.reconnectHold)
    }

    public var screenshotSizes: [Int?] {
        state.withLock { $0.screenshotSizes }
    }

    // Every display shows what the first does.
    public func screenshot(display index: Int, maxPixelSize: Int?) async throws -> Screenshot {
        try checkPort(index)
        state.withLock { $0.screenshotSizes.append(maxPixelSize) }
        let display = try currentDisplay()
        let size: (width: Int, height: Int) =
            maxPixelSize.map { MachineThumbnail.fitted(width: display.width, height: display.height, maxPixelSize: $0) }
            ?? (display.width, display.height)
        return Screenshot(
            png: Data(), width: size.width, height: size.height, frame: maxPixelSize == nil ? display.frame : nil,
            display: index)
    }

    // A machine with ports lists its displays, each connected one at the size it shows (ADR-0226).
    public func machineDisplays() async -> MachineDisplays? {
        guard spec.hasDisplayPorts, let display = spec.display else { return nil }
        let shown = guest.shownDisplays
        let connected = connectedPorts
        let entries = (0..<spec.scanouts).map { index in
            let size = index == 0 ? nil : shown[index]
            return MachineDisplays.Entry(
                display: index, connected: connected.contains(index), width: size?.width ?? display.width,
                height: size?.height ?? display.height, scale: display.scale, takesPointer: index == 0)
        }
        return MachineDisplays(displays: entries, source: .device)
    }

    // Monitors plug in and out of a machine with ports, port 0 always among them.
    public func setConnectedDisplays(_ connected: Set<Int>) async throws {
        guard spec.hasDisplayPorts else {
            throw DisplayError.noSuchDisplay(index: connected.max() ?? 0, count: 1)
        }
        state.withLock { $0.connected = connected.filter { (0..<spec.scanouts).contains($0) }.union([0]) }
    }

    private var connectedPorts: Set<Int> {
        state.withLock { $0.connected } ?? Set(0..<max(spec.displays, 1))
    }

    // As the engine's: a machine with ports has each of them from the start, and shows those with a monitor.
    private func checkPort(_ index: Int) throws {
        guard spec.hasDisplayPorts else { return try spec.checkDisplay(index) }
        guard (0..<spec.scanouts).contains(index) else {
            throw DisplayError.noSuchDisplay(index: index, count: spec.scanouts)
        }
        let connected = connectedPorts
        guard connected.contains(index) else { throw DisplayError.notConnected(index: index, connected: connected) }
    }

    // A display after the first shows what the guest set it to, else what the first does.
    public func displayState(display index: Int) async throws -> DisplayState {
        try checkPort(index)
        var shown = try currentDisplay()
        if index > 0, let further = guest.shownDisplays[index] {
            (shown.width, shown.height) = further
        }
        await pass(\.displayStateHold)
        return shown
    }

    public var countedFrame: FrameID? {
        get async { try? currentDisplay().frame }
    }

    // Reads of the display answer what it showed when they began, once released, as reads that take their time.
    public func holdDisplayStates() {
        state.withLock { $0.displayStateHold.isOn = true }
    }

    public func releaseDisplayStates() {
        release(\.displayStateHold)
    }

    // What the guest last had Windows show, or the spec's display. Another size starts an epoch, as a read of the
    // engine's display does.
    private func currentDisplay() throws -> DisplayState {
        let shown = try shownSize()
        return state.withLock { state in
            if let size = state.epochSize, size != shown {
                state.frame = FrameID(epoch: state.frame.epoch.next(), number: state.frame.number + 1)
            } else if state.startsAnEpochAtEachRead {
                state.frame.epoch = state.frame.epoch.next()
            }
            state.epochSize = shown
            let placed = state.pointer.flatMap {
                $0.width == shown.width && $0.height == shown.height ? $0.point : nil
            }
            return DisplayState(
                frame: state.frame, width: shown.width, height: shown.height, pointer: placed,
                undrawn: state.undrawn, isResizing: state.isResizing, source: state.displaySource)
        }
    }

    // The display between two sizes, and its end at a size, as a Virtualization.framework reconfiguration's.
    public func beginResize() {
        state.withLock { $0.isResizing = true }
    }

    public func endResize(width: Int, height: Int) {
        state.withLock { state in
            state.isResizing = false
            state.reconfigured = (width, height)
        }
    }

    // At the same frame number, so only the epoch tells one read from the last.
    public var startsAnEpochAtEachRead: Bool {
        get { state.withLock { $0.startsAnEpochAtEachRead } }
        set { state.withLock { $0.startsAnEpochAtEachRead = newValue } }
    }

    public var performedFrames: [FrameID?] {
        state.withLock { $0.performedFrames }
    }

    public var undrawn: String? {
        get { state.withLock { $0.undrawn } }
        set { state.withLock { $0.undrawn = newValue } }
    }

    private func shownSize() throws -> (width: Int, height: Int) {
        guard let display = spec.display else { throw FakeMachineError.noDisplay }
        return guest.shownDisplay ?? state.withLock { $0.reconfigured } ?? (display.width, display.height)
    }

    // Whether a Virtualization.framework display ends its reconfigurations, as a guest that takes the size does.
    public var endsReconfigurations: Bool {
        get { state.withLock { $0.endsReconfigurations } }
        set { state.withLock { $0.endsReconfigurations = newValue } }
    }

    // What the display device answers to the next resizes, one each; then it acknowledges.
    public var deviceResults: [DisplayDeviceResult] {
        get { state.withLock { $0.deviceResults } }
        set { state.withLock { $0.deviceResults = newValue } }
    }

    public var resizes: [DisplaySpec] {
        state.withLock { $0.resizes }
    }

    public var resizedDisplays: [Int] {
        state.withLock { $0.resizedDisplays }
    }

    // Resizes wait, as for a driver's acknowledgement, until released.
    public func holdDisplayResizes() {
        state.withLock { $0.resizeHold.isOn = true }
    }

    public func releaseDisplayResizes() {
        release(\.resizeHold)
    }

    // A Linux guest step's start and its answer, in order (ADR-0136).
    public enum GuestStepMark: Hashable, Sendable {
        case began(within: Duration)
        case ended(answered: Bool)
    }

    public var guestStepMarks: [GuestStepMark] {
        state.withLock { $0.guestStepMarks }
    }

    public func guestStepBegan(within limit: Duration) async {
        state.withLock { $0.guestStepMarks.append(.began(within: limit)) }
    }

    public func guestStepEnded(answered: Bool) async {
        state.withLock { $0.guestStepMarks.append(.ended(answered: answered)) }
    }

    public func resizeDisplay(_ index: Int, to display: DisplaySpec) async throws -> DisplayDeviceResult {
        guard spec.display != nil else { throw FakeMachineError.noDisplay }
        let connected = connectedPorts
        guard connected.contains(index) else { throw DisplayError.notConnected(index: index, connected: connected) }
        state.withLock { state in
            state.resizes.append(display)
            state.resizedDisplays.append(index)
        }
        await pass(\.resizeHold)
        let result = state.withLock { state in
            state.deviceResults.isEmpty ? DisplayDeviceResult.acknowledged : state.deviceResults.removeFirst()
        }
        let ends = state.withLock { state in
            guard spec.boot.engine == .virtualization, result == .acknowledged, state.endsReconfigurations else {
                return false
            }
            state.reconfigured = (display.width, display.height)
            return true
        }
        if ends {
            continuation.yield(.displayChanged(display))
        }
        return result
    }

    // The screen changes with every input and at no other time.
    public func waitForDisplay(_ condition: DisplayCondition, timeout: Duration, display index: Int) async throws
        -> DisplayWait
    {
        try checkPort(index)
        let current = try currentDisplay()
        switch condition {
        case .changed(let frame): return DisplayWait(state: current, isSatisfied: current.frame.changed(since: frame))
        case .stable: return DisplayWait(state: current, isSatisfied: true)
        }
    }

    // Input does its actions and then waits, as for a guest slow to take its reports, until released.
    public func holdInput() {
        state.withLock { $0.inputHold.isOn = true }
    }

    public func releaseInput() {
        release(\.inputHold)
    }

    // Takes its time between actions, as a machine's devices do. The frame is compared with the size of the same read,
    // as the engines compare it.
    public func perform(_ actions: [InputAction], shown frame: FrameID?) async throws {
        guard spec.display != nil else { throw FakeMachineError.noDisplay }
        state.withLock { $0.performedFrames.append(frame) }
        try InputAction.check(actions, against: frame, shown: try currentDisplay())
        for action in actions {
            let shown = try shownSize()
            let (interval, order) = state.withLock { state in
                state.performed.append(action)
                if let point = action.points.last {
                    state.pointer = (point, shown.width, shown.height)
                }
                return (state.typingInterval, state.order)
            }
            order?.append("perform \(Mirror(reflecting: action).children.first?.label ?? "\(action)")")
            let keys: Int? =
                switch action {
                case .type(let text): text.count
                case .keystrokes(let runs): runs.reduce(0) { $0 + $1.keys.count }
                default: nil
                }
            if let keys, let interval {
                do {
                    for _ in 0..<keys {
                        try await Task.sleep(for: interval)
                        state.withLock { $0.typed += 1 }
                    }
                } catch {
                    order?.append("input ended")
                    throw error
                }
            }
            await Task.yield()
        }
        await pass(\.inputHold)
        state.withLock { $0.frame.number += 1 }
    }

    // As the engines: each press, move, scroll and character inside the gate, releases outside it.
    public func performViewInput(_ actions: [InputAction], shown frame: FrameID?, deadline: InputDeadline) async throws
    {
        guard spec.display != nil else { throw FakeMachineError.noDisplay }
        state.withLock { $0.viewFrames.append(frame) }
        try InputAction.check(actions, against: frame, shown: try currentDisplay())
        await pass(\.inputHold)
        for action in actions {
            let shown = try shownSize()
            let deliver = {
                self.state.withLock { state in
                    state.viewInput.append(action)
                    state.performed.append(action)
                    if let point = action.points.last {
                        state.pointer = (point, shown.width, shown.height)
                    }
                }
            }
            switch action {
            case .keyUp, .buttonUp:
                deliver()
            default:
                guard try deadline.admit(deliver) == .delivered else { throw InputError.inputExpired }
            }
            await Task.yield()
        }
        state.withLock { $0.frame.number += 1 }
    }

    public let views = FakeViewSource()
    // The agent's DNS connections (ADR-0015, amended).
    public let dns = FakeGuestDNS()

    public func openGuestDNS() async throws -> any GuestDNSChannel {
        try dns.open()
    }

    public func viewSource() async throws -> any ViewSource {
        guard spec.display != nil else { throw FakeMachineError.noDisplay }
        return views
    }

    public var viewInput: [InputAction] { state.withLock { $0.viewInput } }
    public var viewFrames: [FrameID?] { state.withLock { $0.viewFrames } }

    // As the engine: the relative mouse's motion leaves the tablet's point unknown.
    public func perform(_ pointer: WindowPointer) async throws {
        guard spec.display != nil else { throw FakeMachineError.noDisplay }
        let order = state.withLock { state in
            state.performedWindowPointers.append(pointer)
            if case .mouse(let report) = pointer, report.moves {
                state.pointer = nil
            }
            return state.order
        }
        switch pointer {
        case .mouse: order?.append("perform mouse")
        case .zoom: order?.append("perform zoom")
        }
        await Task.yield()
        await pass(\.inputHold)
    }

    public func releaseHeldInput() async {
        let order = state.withLock { state in
            state.releases += 1
            return state.order
        }
        order?.append("release")
    }

    // Text is typed a character every `interval`, which a cancelled task stops.
    public func typeSlowly(every interval: Duration) {
        state.withLock { $0.typingInterval = interval }
    }

    public var typed: Int {
        state.withLock { $0.typed }
    }

    public var releases: Int {
        state.withLock { $0.releases }
    }

    public func record(into order: EventOrder) {
        state.withLock { $0.order = order }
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

    // The shares set, the start and the restore, in order (ADR-0082).
    public var steps: [String] {
        state.withLock { $0.steps }
    }

    public func setShares(_ shares: [SharedFolder], outside protected: [URL]) async throws -> [ShareStatus] {
        return state.withLock { state in
            state.shareChanges.append(shares)
            state.steps.append("shares")
            state.protectedFolders = protected
            return shares.map { share in
                ShareStatus(
                    share: share,
                    problem: state.unopenableFolders.contains(share.folder) ? "the worker cannot open it" : nil)
            }
        }
    }

    // Each offset the machine's clock changed to, in order; as the engine's, it ignores the one it counts.
    public var realTimeClockOffsets: [RealTimeClockOffset] {
        state.withLock { $0.realTimeClockOffsets }
    }

    public func setRealTimeClock(_ offset: RealTimeClockOffset) async throws {
        guard spec.boot.engine == .hypervisor else { throw FakeMachineError.noRealTimeClock }
        state.withLock { state in
            if state.realTimeClockOffsets.last != offset {
                state.realTimeClockOffsets.append(offset)
            }
        }
    }

    // Each sound setting the machine was given, and each word on whether an agent drives, which `steps` also lists
    // (ADR-0099).
    public var soundSettings: [SoundSettings] {
        state.withLock { $0.soundSettings }
    }

    public var agentDrives: [Bool] {
        state.withLock { $0.agentDrives }
    }

    public func setSound(_ settings: SoundSettings) async throws {
        guard spec.takesSound else { throw SoundError.notOnThisMachine }
        state.withLock { $0.soundSettings.append(settings) }
    }

    public func setAgentDrives(_ drives: Bool) async {
        state.withLock { state in
            state.agentDrives.append(drives)
            state.steps.append("agent drives \(drives)")
        }
    }

    // The streams a run on Virtualization.framework gets, as the engine builds them (ADR-0144 point 8).
    func buildSound(macHasInput: Bool) {
        let built = spec.frameworkSound?.built { macHasInput }
        state.withLock { $0.builtSound = built }
    }

    // A Virtualization machine's keeps the run's streams whatever the settings say since, as the framework's (ADR-0144).
    public func soundStatus() async -> SoundStatus? {
        guard spec.takesSound else { return nil }
        return state.withLock { state in
            let settings = state.soundSettings.last ?? spec.sound ?? .quiet
            guard let thisRun = state.builtSound else { return SoundStatus(settings: settings) }
            let microphone = thisRun.microphone(
                setting: settings.microphone, agentDrives: state.agentDrives.last ?? false, access: .undetermined)
            return SoundStatus(settings: settings, thisRun: thisRun, microphone: microphone, access: .undetermined)
        }
    }

    // MARK: - Camera (ADR-0198)

    public var cameraSettings: [CameraSettings] {
        state.withLock { $0.cameraSettings }
    }

    public func setCamera(_ settings: CameraSettings) async throws {
        guard spec.takesCamera else { throw CameraError.notOnThisMachine }
        state.withLock { $0.cameraSettings.append(settings) }
    }

    // The last settings, with the state an agent's lease leaves them.
    public func cameraStatus() async -> CameraStatus? {
        guard spec.takesCamera else { return nil }
        return state.withLock { state in
            let settings = state.cameraSettings.last ?? spec.camera ?? .off
            let held = settings.on && state.agentDrives.last == true
            return CameraStatus(settings: settings, state: held ? .heldForAgent : nil)
        }
    }

    // MARK: - Discs (ADR-0152)

    func loadDiscs(_ discs: MachineDiscs, takes: Bool, guest: FakeDiscGuest) {
        state.withLock { state in
            state.startDiscs = discs
            state.takesDiscs = takes
            state.discGuest = guest
            state.drives = (spec.discDrives ?? []).indices.map { index in
                let disc = discs.disc(inDrive: index)
                return (disc, disc != nil && guest != .letsGo)
            }
        }
    }

    // The discs the machine was made with.
    public var startDiscs: MachineDiscs {
        state.withLock { $0.startDiscs }
    }

    // "insert osmdisc1.iso in 1", "eject 1", "eject 1, forced", "ask 1", in order.
    public var discChanges: [String] {
        state.withLock { $0.discChanges }
    }

    public var takesDiscs: Bool {
        get async { state.withLock { $0.takesDiscs } }
    }

    // How long a guest that ejects on request takes to answer.
    public var guestEjectDelay: Duration {
        get { state.withLock { $0.guestEjectDelay } }
        set { state.withLock { $0.guestEjectDelay = newValue } }
    }

    // The machine stops while a disc goes in, and the insert returns after the run ended.
    public var stopsAsADiscGoesIn: Bool {
        get { state.withLock { $0.stopsAsADiscGoesIn } }
        set { state.withLock { $0.stopsAsADiscGoesIn = newValue } }
    }

    // What the next preparations fail with, as Virtualization.framework's clone of a disc on another volume.
    public var discPreparationFailure: ServiceError? {
        get { state.withLock { $0.preparationFailure } }
        set { state.withLock { $0.preparationFailure = newValue } }
    }

    public var preparedDiscs: [FakePreparedDisc] {
        state.withLock { $0.preparedDiscs }
    }

    public func prepareDisc(_ disc: OpenedDisc, for index: Int, within limit: Duration) async throws
        -> any PreparedDisc
    {
        try state.withLock { state in
            guard state.drives.indices.contains(index) else { throw FakeMachineError.noDiscDrive }
            if let failure = state.preparationFailure { throw failure }
            let prepared = FakePreparedDisc(opened: disc)
            state.preparedDiscs.append(prepared)
            return prepared
        }
    }

    public func insertDisc(_ disc: any PreparedDisc, into index: Int, within limit: Duration) async throws
        -> DiscStatus
    {
        let (status, guest, stops) = try state.withLock { state in
            guard state.drives.indices.contains(index) else { throw FakeMachineError.noDiscDrive }
            let held = state.discGuest != .letsGo
            state.drives[index] = (disc.opened, held)
            state.discChanges.append("insert \(disc.opened.name) in \(index + 1)")
            return (
                DiscStatus(drive: index + 1, disc: disc.opened.path, isHeldByGuest: held), state.discGuest,
                state.stopsAsADiscGoesIn
            )
        }
        if guest == .ejectsAsItGoesIn {
            guestEjects(index)
            try? await Task.sleep(for: .milliseconds(50))
        }
        if stops {
            finish(with: .stopped)
            try? await Task.sleep(for: .milliseconds(200))
        }
        return status
    }

    // A guest that holds the disc and ejects on request does so a moment later, as udev answers an eject request; one
    // that ejects at once does so before the request returns.
    public func ejectDisc(from index: Int, force: Bool) async throws -> DiscEject {
        let (ejection, guest, delay) = try state.withLock { state -> (DiscEject, FakeDiscGuest, Duration) in
            guard state.drives.indices.contains(index) else { throw FakeMachineError.noDiscDrive }
            guard state.drives[index].disc != nil else { return (.empty, .letsGo, .zero) }
            if state.drives[index].isHeld, !force {
                state.discChanges.append("ask \(index + 1)")
                return (.askedGuest, state.discGuest, state.guestEjectDelay)
            }
            state.drives[index] = (nil, false)
            state.discChanges.append("eject \(index + 1)" + (force ? ", forced" : ""))
            return (.ejected, .letsGo, .zero)
        }
        switch (ejection, guest) {
        case (.askedGuest, .ejectsOnRequest):
            Task { [clock] in
                try? await clock.sleep(for: delay)
                guestEjects(index)
            }
        case (.askedGuest, .ejectsAtOnce):
            guestEjects(index)
            try? await Task.sleep(for: .milliseconds(50))
        default:
            break
        }
        return ejection
    }

    // Nil takes devices, as a run on Virtualization.framework's xHCI controller does.
    public var usbRefusalValue: USBRefusal? {
        get { state.withLock { $0.usbRefusal } }
        set { state.withLock { $0.usbRefusal = newValue } }
    }

    // What the next attaches throw, as AccessoryAccess's error for a device another app holds.
    public var usbAttachFailure: (any Error)? {
        get { state.withLock { $0.usbAttachFailure } }
        set { state.withLock { $0.usbAttachFailure = newValue } }
    }

    // What the next detaches throw, the device staying in the guest.
    public var usbDetachFailure: (any Error)? {
        get { state.withLock { $0.usbDetachFailure } }
        set { state.withLock { $0.usbDetachFailure = newValue } }
    }

    // "attach 1", "detach 1", in order.
    public var usbSteps: [String] {
        state.withLock { $0.usbSteps }
    }

    public var usbOtherClasses: [UInt64: [USBClassCode]] {
        get { state.withLock { $0.usbOtherClasses } }
        set { state.withLock { $0.usbOtherClasses = newValue } }
    }

    public var usbLimit: USBNetworkLimit? {
        state.withLock { $0.usbLimit }
    }

    public var usbRefusal: USBRefusal? {
        get async { state.withLock { $0.usbRefusal } }
    }

    public func attachUSB(_ device: HostUSBDevice) async throws {
        try state.withLock { state in
            if let refusal = state.usbRefusal { throw refusal }
            if let failure = state.usbAttachFailure { throw failure }
            if let refusal = state.usbLimit?.refusal(of: state.usbOtherClasses[device.registryID] ?? []) {
                throw refusal
            }
            guard !state.usbAttached.contains(device.registryID) else { throw USBAttachFailure.alreadyAttached }
            state.usbAttached.insert(device.registryID)
            state.usbSteps.append("attach \(device.registryID)")
        }
    }

    public func detachUSB(registryID: UInt64) async throws {
        try state.withLock { state in
            if let failure = state.usbDetachFailure, state.usbAttached.contains(registryID) { throw failure }
            guard state.usbAttached.remove(registryID) != nil else { return }
            state.usbSteps.append("detach \(registryID)")
        }
    }

    public func limitUSB(_ limit: USBNetworkLimit?) async -> [UInt64: USBRefusal] {
        state.withLock { state in
            state.usbLimit = limit
            guard let limit else { return [:] }
            var refused: [UInt64: USBRefusal] = [:]
            for registryID in state.usbAttached {
                refused[registryID] = limit.refusal(of: state.usbOtherClasses[registryID] ?? [])
            }
            return refused
        }
    }

    // The framework's own detach of a device unplugged from the Mac.
    public func unplugUSB(_ registryID: UInt64) {
        let was = state.withLock { state in
            let was = state.usbAttached.remove(registryID) != nil
            if was { state.usbSteps.append("unplugged \(registryID)") }
            return was
        }
        if was {
            emit(.usbDeviceLeft(registryID: registryID))
        }
    }

    public func discs() async -> [DiscStatus] {
        state.withLock { state in
            state.drives.enumerated().map { DiscStatus(drive: $0 + 1, disc: $1.disc?.path, isHeldByGuest: $1.isHeld) }
        }
    }

    // The guest's own eject, as Explorer's Eject or `eject` in Linux on the engine.
    public func guestEjects(_ index: Int) {
        let ejected = state.withLock { state -> OpenedDisc? in
            guard state.drives.indices.contains(index), let disc = state.drives[index].disc else { return nil }
            state.drives[index] = (nil, false)
            state.discChanges.append("guest ejects \(index + 1)")
            return disc
        }
        if let ejected {
            emit(.discEjectedByGuest(drive: index, disc: ejected))
        }
    }

    // Each video the machine was asked for, in order (ADR-0101 point 13).
    public var videos: [FakeVideoRecording] {
        state.withLock { $0.videos }
    }

    // What its videos' starts throw, as a Mac without the hardware encoder; nil lets them start.
    public func refuseVideos(_ error: (any Error)?) {
        state.withLock { $0.videoRefusal = error }
    }

    // Starts wait until let go, as a writer that is slow to start.
    public func holdVideoStarts(_ holds: Bool) {
        videoStartGate.isHeld = holds
    }

    // The starts waiting now.
    public var heldVideoStarts: Int {
        state.withLock { $0.heldVideoStarts }
    }

    public func recordVideo(display index: Int, into file: URL, limits: VideoLimits) async throws
        -> any VideoRecording
    {
        guard spec.display != nil else { throw FakeMachineError.noDisplay }
        try spec.checkDisplay(index)
        if videoStartGate.isHeld {
            state.withLock { $0.heldVideoStarts += 1 }
            try await videoStartGate.pass()
            state.withLock { $0.heldVideoStarts -= 1 }
        }
        return try state.withLock { state in
            if let refusal = state.videoRefusal { throw refusal }
            let video = FakeVideoRecording(file: file, limits: limits)
            state.videos.append(video)
            return video
        }
    }
}

// How a fake machine's guest treats a disc in its drive: it does not hold it, it holds it and ejects it when asked, as
// Linux's udev does, before the request even returns, or it holds it and keeps it (ADR-0152).
// ejectsAsItGoesIn: the guest's eject reaches the runner before the insert returns.
public enum FakeDiscGuest: Sendable, Equatable {
    case letsGo, ejectsOnRequest, ejectsAtOnce, ejectsAsItGoesIn, keeps
}

public final class FakePreparedDisc: PreparedDisc {
    public let opened: OpenedDisc
    private let discarded = Mutex(false)

    init(opened: OpenedDisc) {
        self.opened = opened
    }

    public var isDiscarded: Bool {
        discarded.withLock { $0 }
    }

    public func discard() {
        discarded.withLock { $0 = true }
    }
}

// The installer's answer, which tests change while the set-up agent's responder reads it.
private final class FakeInstaller: Sendable {
    private let answer = Mutex(GuestCommandResult(exitCode: 0))

    var result: GuestCommandResult {
        get { answer.withLock { $0 } }
        set { answer.withLock { $0 = newValue } }
    }
}

public enum FakeMachineError: Error {
    case noDisplay
    case connectionRefused
    case noRealTimeClock
    case cannotRequestStop
    case cannotStop
    case cannotResume
    case stoppedDuringSave
    case noDiscDrive
}
