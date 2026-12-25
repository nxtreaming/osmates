import CoreGraphics
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesFakeMac
import OSMatesScreenViewer
import OSMatesScreenWire
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesPresentation

// A machine on a paired Mac in a window of this Mac: what the window shows, the person's input, the agent's pointer,
// and Sign In, control, Undo Agent Session, power and Send Keys on the other Mac (ADR-0174, ADR-0279).
@MainActor @Suite(.timeLimit(.minutes(1))) struct RemoteMachineModelTests {
    static let display = ScreenDisplay(id: 0, isPrimary: true, width: 1920, height: 1200)
    static let frame = HostMessage.frame(
        VideoFrame(display: 0, configuration: 1, isKey: true, sequence: 1, microseconds: 0, data: Data([1])))

    final class Renderer: ScreenRendering {
        func configure(_ configuration: VideoConfiguration) {}
        func show(_ frame: VideoFrame) -> Bool { true }
        func clear() {}
    }

    struct Speaker: SoundPlaying {
        func play(_ packet: Data) {}
        func stop() {}
    }

    final class Asked: Sendable {
        let signIns = Mutex<[Bool]>([])
        let controls = Mutex<[PersonControl]>([])
        let signInStatus = Mutex(Verification.Status.verified)
        let refusal = Mutex<ServiceError?>(nil)
        let opens = Mutex(0)
        // What the next open leads to, else the first one.
        let nextScreen = Mutex<FakeScreen?>(nil)
        let sessionUndo = Mutex<RemoteSessionUndo?>(nil)
        let undone = Mutex<[UUID]>([])
        let powers = Mutex<[RemoteMachinePower]>([])
        // A power change waits until this is true.
        let powerAnswers = Mutex(true)
    }

    let screen = FakeScreen(displays: [display])
    let asked = Asked()

    func model(
        system: GuestOperatingSystem = .windows, engine: VirtualMachineEngineKind? = .hypervisor,
        acceleratedGraphics: Bool? = nil, isRefused: Bool = false
    ) -> RemoteMachineModel {
        let (screen, asked) = (screen, asked)
        let viewer = ScreenViewer(renderer: Renderer(), sound: Speaker()) {
            () async throws(ScreenViewer.OpenFailure) -> any ScreenChannel in
            if isRefused { throw .final }
            asked.opens.withLock { $0 += 1 }
            return (asked.nextScreen.withLock { $0 } ?? screen).channel
        }
        let model = RemoteMachineModel(
            machine: RemoteMachine(
                id: VirtualMachineID(), name: "win", state: .running, system: system, engine: engine,
                acceleratedGraphics: acceleratedGraphics),
            on: "Studio",
            connection: RemoteMachineModel.Connection(
                screen: viewer,
                signIn: { locked in
                    asked.signIns.withLock { $0.append(locked) }
                    if let refusal = asked.refusal.withLock({ $0 }) { throw refusal }
                    return asked.signInStatus.withLock { $0 }
                },
                control: { change in
                    asked.controls.withLock { $0.append(change) }
                    if let refusal = asked.refusal.withLock({ $0 }) { throw refusal }
                },
                sessionUndo: { asked.sessionUndo.withLock { $0 } },
                undoAgentSession: { undo, confirm in
                    guard await confirm(undo) else { return }
                    if let refusal = asked.refusal.withLock({ $0 }) { throw refusal }
                    asked.undone.withLock { $0.append(undo.snapshot) }
                },
                power: { action in
                    asked.powers.withLock { $0.append(action) }
                    while !asked.powerAnswers.withLock({ $0 }) {
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    if let refusal = asked.refusal.withLock({ $0 }) { throw refusal }
                }))
        model.bounds = CGSize(width: 1000, height: 625)
        model.show(width: 1000, height: 625, scale: 2, framesPerSecond: 60)
        return model
    }

    func showing(_ model: RemoteMachineModel) async throws {
        model.open()
        screen.send(Self.frame)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            model.phase == .showing && model.takesInput
        }
    }

    func drive(_ model: RemoteMachineModel, isPaused: Bool) {
        var machine = model.machine
        machine.control = ControlSummary(holder: "“codex”", name: "codex", isPaused: isPaused)
        model.update(machine)
    }

    func inputs(_ count: Int) async throws -> [ScreenInput] {
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { screen.inputs.count >= count }
        return screen.inputs
    }

    static func pointer(_ buttons: PointerButtons, x: Int, y: Int) -> ScreenInput {
        .pointer(
            display: 0, buttons: buttons, x: ScreenWire.place(ofPixel: x, side: 1920),
            y: ScreenWire.place(ofPixel: y, side: 1200))
    }

    @Test func theWindowShowsTheMachineAndAsksForNoMorePixelsThanItHas() async throws {
        let model = model()
        #expect(model.phase == .opening && !model.takesInput)
        try await showing(model)
        let view = screen.messages.compactMap { if case .view(let view) = $0 { view } else { nil } }.last
        #expect(view?.displays.map { [$0.width, $0.height] } == [[2000, 1250]] && view?.frameRate == 60)
    }

    @Test func aPressOutsideTheVideoIsNotSentAndMovesClampToItsEdge() async throws {
        let model = model()
        model.bounds = CGSize(width: 1200, height: 625)
        try await showing(model)
        model.pointer(.press(.left), x: 50, y: 300)
        model.pointer(.press(.left), x: 600.2, y: 313)
        model.pointer(.release(.left), x: 1190, y: 700)
        let sent = try await inputs(4)
        #expect(sent.first == Self.pointer([], x: 960, y: 600), "the bars take no press")
        #expect(sent.contains(Self.pointer(.left, x: 960, y: 600)))
        #expect(sent.last == Self.pointer([], x: 1919, y: 1199))
    }

    @Test func whatATrackpadScrollsLessThanAStepGoesWithTheNext() async throws {
        let model = model()
        try await showing(model)
        for _ in 0..<4 { model.pointer(.scroll(deltaX: 0, deltaY: 0.005), x: 500, y: 312.5) }
        let scrolls = { screen.inputs.filter { if case .scroll = $0 { true } else { false } } }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            scrolls() == [.scroll(dx: 0, dy: 1), .scroll(dx: 0, dy: 1)]
        }
    }

    @Test func aHeldViewSaysWhyUntilThereIsAPicture() async throws {
        let model = model(system: .macOS)
        try await showing(model)
        screen.set(noPicture: RemoteViewReason.locked.code)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.phase == .held(.locked) }
        #expect(model.heldExplanation?.problem.description.contains("locked") == true)
        #expect(model.heldOffersSignIn)
        screen.set(noPicture: 0)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.phase == .showing }
        #expect(!model.heldOffersSignIn)
    }

    @Test(
        arguments: [
            (ScreenClose.machineStopped, RemoteMachineModel.End.machineStopped), (.deviceRemoved, .notAllowed),
            (.malformed, .malformed),
        ])
    func theOtherMacsEndIsTheWindows(_ close: ScreenClose, _ end: RemoteMachineModel.End) async throws {
        let model = model()
        try await showing(model)
        screen.end(close)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.phase == .ended(end) }
        #expect(!model.isOpen && !model.takesInput)
    }

    @Test func aRefusalSaysWhy() async throws {
        let full = model()
        try await showing(full)
        screen.end(.tooManyViewers)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { !full.isOpen }
        guard case .refused(let explanation) = full.phase else {
            Issue.record("\(full.phase)")
            return
        }
        #expect(explanation.problem.description.contains("2 places") && !full.canSignIn)

        let away = model(isRefused: true)
        away.open()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            if case .refused = away.phase { true } else { false }
        }
        // The other Mac refuses a machine that is off too, which is no trouble.
        away.update(RemoteMachine(id: away.machine.id, name: "win", state: .stopped, system: .windows))
        #expect(away.phase == .ended(.machineStopped) && away.canStart)
    }

    @Test func takeControlAndResumeAgentFollowTheOtherMacsLease() async throws {
        let model = model()
        try await showing(model)
        #expect(!model.canTakeControl && !model.canResumeAgent)
        drive(model, isPaused: false)
        #expect(model.canTakeControl)
        await model.takeControl()
        drive(model, isPaused: true)
        #expect(!model.canTakeControl && model.canResumeAgent)
        await model.resumeAgent()
        #expect(asked.controls.withLock { $0 } == [.pause, .resume])

        asked.refusal.withLock { $0 = .remoteUnavailable("No agent drives win.") }
        await model.resumeAgent()
        guard case .refused(.resumeAgent, let text) = model.actionFailure else {
            Issue.record("\(String(describing: model.actionFailure))")
            return
        }
        #expect(text.description.contains("No agent drives win"))
    }

    @Test func whileAnAgentDrivesTheWindowTakesNoInput() async throws {
        let model = model()
        try await showing(model)
        screen.set(takesInput: false)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { !model.takesInput }
        model.key(.down(.a))
        model.pointer(.press(.left), x: 500, y: 312.5)
        screen.set(takesInput: true)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.takesInput }
        model.key(.down(.b))
        #expect(try await inputs(1) == [.key(usage: 0x05, isDown: true)])
    }

    @Test func signInIsForMacOSAndWindowsAndSaysWhenThePasswordWasNotTaken() async throws {
        #expect(!model(system: .linux).canSignIn)
        let model = model(system: .windows)
        try await showing(model)
        #expect(model.canSignIn && !model.heldOffersSignIn)
        await model.signIn(assumingLocked: false)
        #expect(asked.signIns.withLock { $0 } == [false] && model.actionFailure == nil)
        asked.signInStatus.withLock { $0 = .failed }
        await model.signIn(assumingLocked: true)
        #expect(asked.signIns.withLock { $0 } == [false, true] && model.actionFailure == .signInFailed)
    }

    @Test func closingTheWindowLetsGoAndTakesNoMoreInput() async throws {
        let model = model()
        try await showing(model)
        model.key(.down(.a))
        model.close()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { screen.isClosed }
        #expect(model.phase == .ended(.closed))
        model.key(.down(.b))
        #expect(!screen.inputs.contains(.key(usage: 0x05, isDown: true)))
    }

    // ADR-0085: drawn while the agent drives and the view shows.
    @Test func theAgentsPointerShowsWhileTheAgentDrives() async throws {
        let model = model()
        try await showing(model)
        drive(model, isPaused: false)
        func point(_ x: Int, _ y: Int) {
            screen.send(
                .pointer(
                    display: 0, slot: ScreenWire.pointerInPicture, x: ScreenWire.place(ofPixel: x, side: 1920),
                    y: ScreenWire.place(ofPixel: y, side: 1200)))
        }
        point(480, 300)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            model.agentPointer == DisplayPoint(x: 480, y: 300)
        }
        let place = try #require(model.agentPointerPlace)
        #expect(abs(place.x - 250) < 1 && abs(place.y - 156.25) < 1)

        screen.set(noPicture: RemoteViewReason.locked.code)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.phase == .held(.locked) }
        #expect(model.agentPointerPlace == nil, "a held view shows none")
        screen.set(noPicture: 0)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.agentPointerPlace != nil }
        drive(model, isPaused: true)
        #expect(model.agentPointerPlace == nil, "the person has the machine")
    }

    // ADR-0077 point 10: the snapshot goes back only once the person confirmed it.
    @Test func endAndUndoAgentSessionFollowTheLeaseAndUndoAsksThePersonFirst() async throws {
        let model = model()
        try await showing(model)
        #expect(!model.canEndAgentSession && !model.canUndoAgentSession)
        await model.endAgentSession()
        #expect(asked.controls.withLock { $0 }.isEmpty, "no agent, nothing to end")
        drive(model, isPaused: true)
        #expect(model.canEndAgentSession && model.canUndoAgentSession)

        await model.undoAgentSession()
        #expect(model.actionFailure == .noSessionSnapshot)
        model.actionFailure = nil

        let snapshot = RemoteSessionUndo(
            snapshot: UUID(), createdAt: Date(timeIntervalSince1970: 2_000_000_000), agent: "codex",
            savedFirst: .wholeMachine)
        asked.sessionUndo.withLock { $0 = snapshot }
        await model.undoAgentSession()
        #expect(asked.undone.withLock { $0 }.isEmpty && model.actionFailure == nil, "nobody confirmed: nothing goes")

        let confirmed = Locked<[RemoteSessionUndo]>([])
        model.confirmUndo = { undo in
            confirmed.withLock { $0.append(undo) }
            return true
        }
        await model.undoAgentSession()
        #expect(confirmed.withLock { $0 } == [snapshot])
        #expect(asked.undone.withLock { $0 } == [snapshot.snapshot])
        #expect(!model.isUndoing)

        asked.refusal.withLock { $0 = .remoteUnavailable("The machine is busy.") }
        await model.undoAgentSession()
        guard case .refused(.undoAgentSession, let text) = model.actionFailure else {
            Issue.record("\(String(describing: model.actionFailure))")
            return
        }
        #expect(text.description.contains("The machine is busy"))
        await model.endAgentSession()
        #expect(asked.controls.withLock { $0 } == [.end])
        guard case .refused(.endAgentSession, _) = model.actionFailure else {
            Issue.record("\(String(describing: model.actionFailure))")
            return
        }
    }

    @Test func powerFollowsTheMachinesStateWaitsForItsAnswerAndStartViewsTheMachineAgain() async throws {
        let model = model()
        try await showing(model)
        #expect(model.canShutDown && model.canSuspend && !model.canStart && !model.isMachineOff)

        asked.powerAnswers.withLock { $0 = false }
        let shuttingDown = Task { await model.shutDown() }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.powering == .shutDown }
        #expect(!model.canShutDown && !model.canSuspend, "one change at a time")
        asked.powerAnswers.withLock { $0 = true }
        await shuttingDown.value
        #expect(model.powering == nil && asked.powers.withLock { $0 } == [.shutDown])

        screen.end(.machineStopped)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.phase == .ended(.machineStopped) }
        model.update(RemoteMachine(id: model.machine.id, name: "win", state: .suspended, system: .windows))
        #expect(model.isMachineOff && model.canStart && !model.canShutDown && model.startAction == .resume)
        model.update(RemoteMachine(id: model.machine.id, name: "win", state: .stopped, system: .windows))
        #expect(model.startAction == .start)

        asked.refusal.withLock { $0 = .remoteUnavailable("The volume is gone.") }
        await model.start()
        guard case .refused(.power(.start), let text) = model.actionFailure else {
            Issue.record("\(String(describing: model.actionFailure))")
            return
        }
        #expect(text.description.contains("The volume is gone"))
        #expect(asked.opens.withLock { $0 } == 1, "a refused start opens nothing")

        asked.refusal.withLock { $0 = nil }
        let next = FakeScreen(displays: [Self.display])
        asked.nextScreen.withLock { $0 = next }
        await model.start()
        #expect(asked.powers.withLock { $0 } == [.shutDown, .start, .start])
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.isOpen }
        next.send(Self.frame)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.phase == .showing }

        // A window closed while its start waits opens nothing.
        model.update(RemoteMachine(id: model.machine.id, name: "win", state: .stopped, system: .windows))
        asked.powerAnswers.withLock { $0 = false }
        let starting = Task { await model.start() }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.powering == .start }
        model.close()
        asked.powerAnswers.withLock { $0 = true }
        await starting.value
        #expect(asked.opens.withLock { $0 } == 2 && model.phase == .ended(.closed))
    }

    // ADR-0048: the machine window's keys for the system and engine, each as the view's key changes.
    @Test func sendKeysGoesAsTheViewsKeysAndOffersWhatTheEngineTakes() async throws {
        let model = model()
        #expect(!model.canSendKeys, "no view yet")
        try await showing(model)
        #expect(model.sendKeys == SendKeys.groups(for: .windows, keyboard: .everyKey))
        #expect(model.lackingKeys == SendKeys.lacking(for: .windows, keyboard: .everyKey) && !model.lackingKeys.isEmpty)
        #expect(model.canSendKeys)
        model.send(.controlAltDelete)
        let (control, option, delete) = (UInt16(0xE0), UInt16(0xE2), UInt16(0x4C))
        #expect(
            try await inputs(6) == [
                .key(usage: control, isDown: true), .key(usage: option, isDown: true),
                .key(usage: delete, isDown: true), .key(usage: delete, isDown: false),
                .key(usage: option, isDown: false), .key(usage: control, isDown: false),
            ])

        model.update(RemoteMachine(id: model.machine.id, name: "win", state: .paused, system: .windows))
        #expect(!model.canSendKeys)
        model.send(.altTab)
        #expect(screen.inputs.count == 6, "a paused machine takes no keys")

        let linux = self.model(system: .linux, engine: nil)
        #expect(linux.sendKeys == SendKeys.groups(for: .linux, keyboard: .framework))
        #expect(linux.lackingKeys.isEmpty, "without its engine, only the keys both engines take")

        let accelerated = self.model(system: .linux, engine: .virtualization, acceleratedGraphics: true)
        #expect(accelerated.sendKeys == SendKeys.groups(for: .linux, keyboard: .everyKey))
        #expect(accelerated.lackingKeys.contains(.printScreen), "the guest agent's keyboard has every key")
    }
}
