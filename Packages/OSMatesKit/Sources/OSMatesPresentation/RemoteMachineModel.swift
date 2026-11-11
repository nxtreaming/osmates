import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation
import Synchronization

// A machine on a paired Mac in a window of this Mac: its view's frames through the decoder, the worker's marks, holds
// and lease, and the person's input within the viewer's bounds. Points are made on the newest frame the decoder
// admitted, through the video's rect and the frame's placement, so no scale between the guest and this window enters
// them. Input past its bounds, or 10 seconds old without its answer, ends the view (ADR-0174 points 11 and 12).
@MainActor
@Observable
public final class RemoteMachineModel {
    public enum Phase: Hashable, Sendable {
        case opening
        case showing
        // The view stays open and shows the last frame dimmed, until `resumed`.
        case held(RemoteViewReason)
        case ended(RemoteViewEnd)
        // It didn't open: the other Mac refused it, or couldn't be reached.
        case refused(Explanation)
    }

    public typealias Confirm = @MainActor @Sendable (RemoteSessionUndo) async -> Bool
    public typealias Undo = @Sendable (RemoteSessionUndo, _ confirming: @escaping Confirm) async throws -> Void

    // What the window reaches the other Mac through: each view's socket, the decoder of its layer, which every view
    // of the window uses in turn, and Sign In, control, Undo Agent Session and power on the Mac's events connection.
    public struct Connection: Sendable {
        public var open: @Sendable () async throws -> any ViewChannel
        public var decoder: any FrameDecoding
        public var signIn: @Sendable (_ assumingLocked: Bool) async throws -> Verification.Status
        public var control: @Sendable (PersonControl) async throws -> Void
        // What Undo Agent Session returns to, nil without a session snapshot.
        public var sessionUndo: @Sendable () async throws -> RemoteSessionUndo?
        // The revert to the snapshot the person confirmed; a newer one is confirmed again (ADR-0077 point 10).
        public var undoAgentSession: Undo
        public var power: @Sendable (RemoteMachinePower) async throws -> Void

        public init(
            open: @escaping @Sendable () async throws -> any ViewChannel,
            decoder: any FrameDecoding,
            signIn: @escaping @Sendable (_ assumingLocked: Bool) async throws -> Verification.Status,
            control: @escaping @Sendable (PersonControl) async throws -> Void,
            sessionUndo: @escaping @Sendable () async throws -> RemoteSessionUndo?,
            undoAgentSession: @escaping Undo,
            power: @escaping @Sendable (RemoteMachinePower) async throws -> Void
        ) {
            self.open = open
            self.decoder = decoder
            self.signIn = signIn
            self.control = control
            self.sessionUndo = sessionUndo
            self.undoAgentSession = undoAgentSession
            self.power = power
        }
    }

    public struct Timing: Sendable {
        // `alive` while nothing new shows, so the other Mac keeps the view as the person's.
        public var alive: Duration
        public var tick: Duration
        // A trackpad's scroll events in this time go as one.
        public var scroll: Duration

        public init(
            alive: Duration = .seconds(5), tick: Duration = .milliseconds(250), scroll: Duration = .milliseconds(50)
        ) {
            self.alive = alive
            self.tick = tick
            self.scroll = scroll
        }
    }

    // The frame points are made on: its display's epoch and size, and the guest's mode that places it.
    public struct Picture: Hashable, Sendable {
        public var epoch: DisplayEpoch
        public var display: ViewPixels
        public var mode: ViewPixels

        public init(epoch: DisplayEpoch, display: ViewPixels, mode: ViewPixels) {
            self.epoch = epoch
            self.display = display
            self.mode = mode
        }
    }

    public enum Action: Hashable, Sendable {
        case signIn, takeControl, resumeAgent, endAgentSession, undoAgentSession
        case power(RemoteMachinePower)
    }

    // A command the other Mac didn't do.
    public enum ActionFailure: Hashable, Sendable {
        // The machine's system didn't take the password.
        case signInFailed
        // The machine has no snapshot of an agent's session to return to.
        case noSessionSnapshot
        // Why, as osmatesd on either Mac says it.
        case refused(Action, String)
    }

    public enum Pointer: Hashable, Sendable {
        case press(MouseButton)
        case release(MouseButton)
        case move
        case scroll(deltaX: Double, deltaY: Double)
    }

    public let macName: String
    public private(set) var machine: RemoteMachine
    public private(set) var phase: Phase = .opening
    public private(set) var lease: ControlSummary?
    public private(set) var picture: Picture?
    // The agent's pointer the worker sent, on the frame of its epoch.
    public private(set) var agentPointer: ViewPoint?
    public private(set) var isSigningIn = false
    public private(set) var isUndoing = false
    // A Start, Shut Down or Suspend that waits for the other Mac's answer.
    public private(set) var powering: RemoteMachinePower?
    public var actionFailure: ActionFailure?
    // The rect of the window's video area, in its own top-left points.
    public var bounds = ViewRect(x: 0, y: 0, width: 0, height: 0)
    // The window stops its capture as the release chord does: input that could no longer land ended the view.
    @ObservationIgnored public var onStall: (() -> Void)?
    // The window asks the person, as the machine's window does, before each snapshot Undo Agent Session returns to.
    @ObservationIgnored public var confirmUndo: Confirm = { _ in false }

    @ObservationIgnored private let connection: Connection
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private let now: @Sendable () -> Duration
    @ObservationIgnored private var input = ViewerInput()
    @ObservationIgnored private var channel: (any ViewChannel)?
    @ObservationIgnored private var writer: ViewWriter?
    @ObservationIgnored private var receiver: ViewReceiver?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var ticking: Task<Void, Never>?
    @ObservationIgnored private var lastShown: Duration = .zero
    @ObservationIgnored private var lastAlive: Duration = .zero
    // A later open makes an earlier one's socket stale.
    @ObservationIgnored private var openings = 0
    // Scroll events that wait to go as one item, each of which counts as much as a key change.
    @ObservationIgnored private var scrolling: (at: ViewPoint, deltaX: Double, deltaY: Double)?
    @ObservationIgnored private var scrollGoes: Task<Void, Never>?

    public init(
        machine: RemoteMachine, on macName: String, connection: Connection, timing: Timing = Timing(),
        now: (@Sendable () -> Duration)? = nil
    ) {
        self.machine = machine
        self.macName = macName
        self.connection = connection
        self.timing = timing
        let start = ContinuousClock.now
        self.now = now ?? { ContinuousClock.now - start }
    }

    public var isOpen: Bool {
        switch phase {
        case .opening, .showing, .held: true
        case .ended, .refused: false
        }
    }

    // The worker's first mark came, so the person's input goes.
    public var takesInput: Bool { isOpen && input.isReady }

    public var heldReason: RemoteViewReason? {
        if case .held(let reason) = phase { reason } else { nil }
    }

    // Why the view is held, and what to do, worded once for every client.
    public var heldExplanation: Explanation? {
        heldReason.map { Explanation(ServiceError.remoteViewUnavailable(machine: machine.name, reason: $0)) }
    }

    // OSMates types the password the other Mac keeps into macOS and Windows; Linux has no Sign In (ADR-0034).
    public var canSignIn: Bool {
        isOpen && !isSigningIn && (machine.system == .macOS || machine.system == .windows)
    }

    // The held view's own action: its login window or lock is what Sign In ends.
    public var heldOffersSignIn: Bool {
        canSignIn && (heldReason == .loginWindow || heldReason == .locked)
    }

    public var canTakeControl: Bool { isOpen && lease.map { !$0.isPaused } == true }
    public var canResumeAgent: Bool { isOpen && lease?.isPaused == true }
    public var canEndAgentSession: Bool { isOpen && lease != nil }
    // Only the other Mac knows whether a session snapshot exists; Undo asks it first.
    public var canUndoAgentSession: Bool { isOpen && lease != nil && !isUndoing }

    public var isMachineOff: Bool {
        machine.state == .stopped || machine.state == .failed || machine.state == .suspended
    }

    // A suspended machine resumes from its saved memory as a start does (ADR-0064).
    public var startAction: MachineAction { machine.state == .suspended ? .resume : .start }

    public var canStart: Bool { powering == nil && isMachineOff }
    public var canShutDown: Bool { powering == nil && (machine.state == .running || machine.state == .paused) }
    public var canSuspend: Bool { canShutDown }

    // Keys go as the view's input, the person's, as the machine window's Send Keys do (ADR-0048).
    public var canSendKeys: Bool { takesInput && machine.state == .running }
    public var sendKeys: [[SendKeys]] { SendKeys.groups(for: machine.system, keyboard: keyboard) }
    public var lackingKeys: [SendKeys] { SendKeys.lacking(for: machine.system, keyboard: keyboard) }

    // A spec file's machine doesn't say: Windows runs only on the engine, others are given the keys both engines take.
    private var keyboard: SendKeys.Keyboard {
        SendKeys.Keyboard(
            engine: machine.engine ?? (machine.system == .windows ? .hypervisor : .virtualization),
            acceleratedGraphics: machine.acceleratedGraphics == true)
    }

    // The other Mac's state of the machine, as Remote Macs lists it.
    public func update(_ machine: RemoteMachine) {
        guard machine.id == self.machine.id else { return }
        self.machine = machine
    }

    // MARK: - The view's life

    public func open() async {
        stop()
        openings += 1
        let opening = openings
        phase = .opening
        lease = nil
        picture = nil
        agentPointer = nil
        input = ViewerInput()
        let channel: any ViewChannel
        do {
            channel = try await connection.open()
        } catch {
            if opening == openings, phase == .opening {
                phase = .refused(Explanation(error))
            }
            return
        }
        guard opening == openings, phase == .opening else {
            channel.close()
            return
        }
        self.channel = channel
        let writer = ViewWriter(channel)
        self.writer = writer
        let receiver = ViewReceiver(
            decoder: connection.decoder, send: { writer.write($0) },
            shown: { [weak self] frame in Task { @MainActor in self?.shown(frame) } })
        self.receiver = receiver
        lastShown = now()
        lastAlive = now()
        reading = Task { [weak self] in
            for await bytes in channel.messages {
                guard let self, await self.take(bytes, receiver: receiver) else { break }
            }
            await self?.channelEnded(channel)
        }
        ticking = Task { [weak self, timing] in
            while !Task.isCancelled {
                try? await Task.sleep(for: timing.tick)
                self?.tick()
            }
        }
    }

    // The person closed the window: the worker ends the view at the socket's close.
    public func close() {
        openings += 1
        stop()
        if isOpen {
            phase = .ended(.closed)
        }
    }

    private func stop() {
        scrollGoes?.cancel()
        scrollGoes = nil
        scrolling = nil
        reading?.cancel()
        ticking?.cancel()
        reading = nil
        ticking = nil
        channel?.close()
        channel = nil
        writer = nil
        if let receiver {
            Task { await receiver.end() }
        }
        receiver = nil
    }

    private func end(_ end: RemoteViewEnd) {
        guard isOpen else { return }
        input.drop()
        stop()
        phase = .ended(end)
    }

    private func channelEnded(_ ended: any ViewChannel) {
        guard channel === ended else { return }
        end(.closed)
    }

    // False once the view ended.
    private func take(_ bytes: Data, receiver: ViewReceiver) async -> Bool {
        guard isOpen else { return false }
        guard let message = try? ViewMessage.decode(bytes, from: .toViewer) else {
            end(.malformed)
            return false
        }
        switch message {
        case .stream, .frame:
            guard await receiver.take(message) else {
                end(.malformed)
                return false
            }
        case .mark(let milliseconds):
            guard input.read(mark: milliseconds) else {
                end(.malformed)
                return false
            }
            sendInput()
        case .inputDone(let through):
            guard input.done(through: through) else {
                end(.malformed)
                return false
            }
            sendInput()
        case .agentPointer(let point):
            agentPointer = point
        case .lease(let control):
            lease = control
        case .held(let reason):
            phase = .held(reason)
        case .resumed:
            phase = .showing
        case .ended(let ended):
            end(ended)
            return false
        case .ack, .alive, .keyFrame, .input:
            end(.malformed)
            return false
        }
        return isOpen
    }

    private func shown(_ frame: ViewFrame) {
        guard isOpen else { return }
        picture = Picture(epoch: frame.epoch, display: frame.display, mode: frame.mode)
        lastShown = now()
        if phase == .opening {
            phase = .showing
        }
    }

    // Input that waited past its 10 seconds, sent or not, ends the view; `alive` goes while nothing new shows.
    public func tick() {
        guard isOpen else { return }
        let now = now()
        if input.isStalled(at: now) {
            return stall()
        }
        if now - lastShown >= timing.alive, now - lastAlive >= timing.alive {
            lastAlive = now
            writer?.write(.alive)
        }
    }

    private func stall() {
        onStall?()
        end(.inputStalled)
    }

    // MARK: - The person's input

    public func key(_ transition: KeyTransition) {
        sendScroll()
        make(transition.isDown ? .keyDown(transition.key) : .keyUp(transition.key))
    }

    // A pointer event at a place in `bounds`. A press or a scroll outside the video isn't sent; a move or a release
    // there goes to the video's edge.
    public func pointer(_ event: Pointer, x: Double, y: Double) {
        guard let picture else { return }
        let video = ViewGeometry.video(mode: picture.mode, in: bounds)
        let placement = ViewGeometry.placement(mode: picture.mode, display: picture.display)
        let point: DisplayPoint
        switch event {
        case .press, .scroll:
            guard video.contains(x: x, y: y) else { return }
            point = ViewGeometry.displayPoint(
                x: x, y: y, video: video, placement: placement, display: picture.display)
        case .release, .move:
            point = ViewGeometry.clampedDisplayPoint(
                x: x, y: y, video: video, placement: placement, display: picture.display)
        }
        let at = ViewPoint(epoch: picture.epoch, x: point.x, y: point.y)
        if case .scroll(let deltaX, let deltaY) = event {
            return scroll(at: at, deltaX: deltaX, deltaY: deltaY)
        }
        sendScroll()
        switch event {
        case .press(let button): make(.buttonDown(button, at: at))
        case .release(let button): make(.buttonUp(button, at: at))
        case .move, .scroll: make(.move(to: at))
        }
    }

    private func scroll(at point: ViewPoint, deltaX: Double, deltaY: Double) {
        guard isOpen else { return }
        if let waiting = scrolling, waiting.at.epoch == point.epoch {
            scrolling = (point, waiting.deltaX + deltaX, waiting.deltaY + deltaY)
            return
        }
        sendScroll()
        scrolling = (point, deltaX, deltaY)
        scrollGoes = Task { [weak self, timing] in
            try? await Task.sleep(for: timing.scroll)
            guard !Task.isCancelled else { return }
            self?.sendScroll()
        }
    }

    private func sendScroll() {
        scrollGoes?.cancel()
        scrollGoes = nil
        guard let waiting = scrolling else { return }
        scrolling = nil
        let limit = InputAction.maximumNotches
        let deltaX = min(max(waiting.deltaX, -limit), limit)
        let deltaY = min(max(waiting.deltaY, -limit), limit)
        guard deltaX != 0 || deltaY != 0 else { return }
        make(.scroll(at: waiting.at, deltaX: deltaX, deltaY: deltaY))
    }

    // Where the agent's pointer shows in `bounds`: on the frame of its epoch, while the agent drives and the view shows.
    public var agentPointerPlace: (x: Double, y: Double)? {
        guard phase == .showing, lease?.isPaused == false, let picture, let agentPointer,
            agentPointer.epoch == picture.epoch
        else { return nil }
        return ViewGeometry.videoPoint(
            of: agentPointer.displayPoint, video: ViewGeometry.video(mode: picture.mode, in: bounds),
            placement: ViewGeometry.placement(mode: picture.mode, display: picture.display))
    }

    private func make(_ remote: RemoteInput) {
        guard isOpen, remote.isWithinBounds else { return }
        switch input.make(remote, at: now()) {
        case .accepted: sendInput()
        case .notReady: break
        case .stalled: stall()
        }
    }

    private func sendInput() {
        guard let writer else { return }
        for item in input.sendable() {
            writer.write(.input(item))
        }
    }

    // MARK: - Actions on the other Mac

    public func signIn(assumingLocked: Bool) async {
        guard canSignIn else { return }
        isSigningIn = true
        defer { isSigningIn = false }
        do {
            if try await connection.signIn(assumingLocked) == .failed {
                actionFailure = .signInFailed
            }
        } catch {
            actionFailure = .refused(.signIn, Explanation(error).description)
        }
    }

    public func takeControl() async {
        await control(.pause, .takeControl)
    }

    public func resumeAgent() async {
        await control(.resume, .resumeAgent)
    }

    public func endAgentSession() async {
        guard canEndAgentSession else { return }
        await control(.end, .endAgentSession)
    }

    private func control(_ change: PersonControl, _ action: Action) async {
        do {
            try await connection.control(change)
        } catch {
            actionFailure = .refused(action, Explanation(error).description)
        }
    }

    // Asks the other Mac what the undo returns to, then the person, and reverts only to the snapshot they confirmed.
    public func undoAgentSession() async {
        guard canUndoAgentSession else { return }
        isUndoing = true
        defer { isUndoing = false }
        do {
            guard let undo = try await connection.sessionUndo() else {
                actionFailure = .noSessionSnapshot
                return
            }
            try await connection.undoAgentSession(undo) { [weak self] undo in
                await self?.confirmUndo(undo) ?? false
            }
        } catch {
            actionFailure = .refused(.undoAgentSession, Explanation(error).description)
        }
    }

    // Once the machine runs, the window views it again, unless it was closed or opened again meanwhile.
    public func start() async {
        guard canStart else { return }
        let opening = openings
        guard await power(.start), opening == openings, !isOpen else { return }
        await open()
    }

    public func shutDown() async {
        guard canShutDown else { return }
        await power(.shutDown)
    }

    public func suspend() async {
        guard canSuspend else { return }
        await power(.suspend)
    }

    @discardableResult
    private func power(_ action: RemoteMachinePower) async -> Bool {
        powering = action
        defer { powering = nil }
        do {
            try await connection.power(action)
            return true
        } catch {
            actionFailure = .refused(.power(action), Explanation(error).description)
            return false
        }
    }

    public func send(_ keys: SendKeys) {
        guard canSendKeys else { return }
        sendScroll()
        let keystroke = keys.keystroke
        let modifiers = KeyModifier.allCases.filter(keystroke.modifiers.contains).map(\.key)
        for key in modifiers + [keystroke.key] {
            make(.keyDown(key))
        }
        for key in [keystroke.key] + modifiers.reversed() {
            make(.keyUp(key))
        }
    }
}

// The viewer's messages in order, without waiting: what the socket doesn't take now goes when it has room. Acks,
// keep-alives and input are bounded by the view's own rules, so what waits here stays small.
final class ViewWriter: Sendable {
    private let channel: any ViewChannel
    private let state = Mutex((waiting: Data(), waits: false))

    init(_ channel: any ViewChannel) {
        self.channel = channel
    }

    func write(_ message: ViewMessage) {
        state.withLock { $0.waiting.append(message.encoded) }
        drain()
    }

    private func drain() {
        let full = state.withLock { state -> Bool in
            guard !state.waits else { return false }
            while !state.waiting.isEmpty {
                guard let written = channel.write(state.waiting) else {
                    state.waiting = Data()
                    return false
                }
                state.waiting = Data(state.waiting.dropFirst(written))
                if written == 0 || !state.waiting.isEmpty {
                    state.waits = true
                    return true
                }
            }
            return false
        }
        if full {
            channel.whenWritable { [weak self] in
                guard let self else { return }
                self.state.withLock { $0.waits = false }
                self.drain()
            }
        }
    }
}
