import CoreGraphics
import OSMatesApplication
import OSMatesDomain
import OSMatesScreenViewer
import OSMatesScreenWire
import Observation

// A machine on another Mac in a window of this Mac: its screen, and the commands that go to that Mac.
@MainActor
@Observable
public final class RemoteMachineModel {
    public enum Phase: Hashable, Sendable {
        case opening
        case showing
        // The view stays open and shows the last frame dimmed.
        case held(RemoteViewReason)
        case ended(End)
        // It didn't open: the other Mac refused it, or couldn't be reached.
        case refused(Explanation)
    }

    public enum End: Hashable, Sendable, CaseIterable {
        case closed
        case machineStopped
        // A message didn't fit the screen's protocol.
        case malformed
        case notAllowed
    }

    public typealias Confirm = @MainActor @Sendable (RemoteSessionUndo) async -> Bool
    public typealias Undo = @Sendable (RemoteSessionUndo, _ confirming: @escaping Confirm) async throws -> Void

    // What the window reaches the other Mac through.
    public struct Connection: Sendable {
        public var screen: ScreenViewer
        public var signIn: @Sendable (_ assumingLocked: Bool) async throws -> Verification.Status
        public var control: @Sendable (PersonControl) async throws -> Void
        // What Undo Agent Session returns to, nil without a session snapshot.
        public var sessionUndo: @Sendable () async throws -> RemoteSessionUndo?
        // The revert to the snapshot the person confirmed; a newer one is confirmed again (ADR-0077 point 10).
        public var undoAgentSession: Undo
        public var power: @Sendable (RemoteMachinePower) async throws -> Void

        public init(
            screen: ScreenViewer,
            signIn: @escaping @Sendable (_ assumingLocked: Bool) async throws -> Verification.Status,
            control: @escaping @Sendable (PersonControl) async throws -> Void,
            sessionUndo: @escaping @Sendable () async throws -> RemoteSessionUndo?,
            undoAgentSession: @escaping Undo,
            power: @escaping @Sendable (RemoteMachinePower) async throws -> Void
        ) {
            self.screen = screen
            self.signIn = signIn
            self.control = control
            self.sessionUndo = sessionUndo
            self.undoAgentSession = undoAgentSession
            self.power = power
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
        case refused(Action, Explanation)
    }

    public enum Pointer: Hashable, Sendable {
        case press(MouseButton)
        case release(MouseButton)
        case move
        case scroll(deltaX: Double, deltaY: Double)
    }

    public let macName: String
    public private(set) var machine: RemoteMachine
    public private(set) var isSigningIn = false
    public private(set) var isUndoing = false
    // A Start, Shut Down or Suspend that waits for the other Mac's answer.
    public private(set) var powering: RemoteMachinePower?
    public var actionFailure: ActionFailure?
    // The size of the window's video area. Its points run from the top left.
    public var bounds = CGSize.zero
    // The window asks the person, as the machine's window does, before each snapshot Undo Agent Session returns to.
    @ObservationIgnored public var confirmUndo: Confirm = { _ in false }

    @ObservationIgnored private let connection: Connection
    private var isClosed = false
    // What a trackpad scrolled less than a step of the wire's.
    @ObservationIgnored var scrolled = (x: 0.0, y: 0.0)
    @ObservationIgnored var held: PointerButtons = []

    public init(machine: RemoteMachine, on macName: String, connection: Connection) {
        self.machine = machine
        self.macName = macName
        self.connection = connection
    }

    var screen: ScreenViewer { connection.screen }

    public var phase: Phase {
        if isClosed { return .ended(.closed) }
        // The other Mac opens no view of a machine that is off.
        if screen.phase == .ended(.notOpened), isMachineOff { return .ended(.machineStopped) }
        return Phase(screen, machine: machine.name)
    }

    public var lease: ControlSummary? { machine.control }

    public var isOpen: Bool {
        switch phase {
        case .opening, .showing, .held: true
        case .ended, .refused: false
        }
    }

    public var takesInput: Bool { screen.takesInput }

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
    public var sendKeys: [[SendKeys]] { SendKeys.groups(for: machine.system, keyboard: SendKeys.Keyboard(machine)) }
    public var lackingKeys: [SendKeys] { SendKeys.lacking(for: machine.system, keyboard: SendKeys.Keyboard(machine)) }

    // The other Mac's state of the machine, as Remote Macs lists it.
    public func update(_ machine: RemoteMachine) {
        guard machine.id == self.machine.id else { return }
        self.machine = machine
    }

    // MARK: - The view's life

    public func open() {
        isClosed = false
        screen.start()
    }

    public func close() {
        screen.letGo()
        screen.pause()
        isClosed = true
    }

    public func key(_ transition: KeyTransition) {
        screen.key(UInt16(KeyboardUsage.of(transition.key)), isDown: transition.isDown)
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
            actionFailure = .refused(.signIn, Explanation(error))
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
            actionFailure = .refused(action, Explanation(error))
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
            actionFailure = .refused(.undoAgentSession, Explanation(error))
        }
    }

    // Once the machine runs, the window shows it again, unless it was closed or opened again meanwhile.
    public func start() async {
        guard canStart else { return }
        guard await power(.start), !isOpen, !isClosed else { return }
        open()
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
            actionFailure = .refused(.power(action), Explanation(error))
            return false
        }
    }

    public func send(_ keys: SendKeys) {
        guard canSendKeys else { return }
        let keystroke = keys.keystroke
        let modifiers = KeyModifier.allCases.filter(keystroke.modifiers.contains).map(\.key)
        screen.press((modifiers + [keystroke.key]).map { UInt16(KeyboardUsage.of($0)) })
    }
}
