import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Synchronization
import Testing

// A machine on a paired Mac in a window of this Mac: frames acknowledged once admitted, holds, the person's input
// within the viewer's bounds and on the newest admitted frame, the agent's pointer, and Sign In, control, Undo Agent
// Session, power and Send Keys on the other Mac (ADR-0174 points 7, 11 and 12).
@MainActor @Suite(.timeLimit(.minutes(1))) struct RemoteMachineModelTests {
    static let display = ViewPixels(width: 1920, height: 1200)

    final class Clock: Sendable {
        let now = Mutex(Duration.zero)

        func advance(_ by: Duration) {
            now.withLock { $0 += by }
        }
    }

    final class Asked: Sendable {
        let signIns = Mutex<[Bool]>([])
        let controls = Mutex<[PersonControl]>([])
        let signInStatus = Mutex(Verification.Status.verified)
        let refusal = Mutex<ServiceError?>(nil)
        let opens = Mutex(0)
        // The socket of the next open, else the first one.
        let nextChannel = Mutex<FakeViewChannel?>(nil)
        let sessionUndo = Mutex<RemoteSessionUndo?>(nil)
        let undone = Mutex<[UUID]>([])
        let powers = Mutex<[RemoteMachinePower]>([])
        // A power change waits until this is true.
        let powerAnswers = Mutex(true)
    }

    let channel = FakeViewChannel()
    let decoder = FakeFrameDecoder(admitting: true)
    let clock = Clock()
    let asked = Asked()

    func model(
        system: GuestOperatingSystem = .windows, engine: VirtualMachineEngineKind? = .hypervisor,
        acceleratedGraphics: Bool? = nil, state: VirtualMachineState = .running, refusing: ServiceError? = nil,
        stalled: (() -> Void)? = nil
    ) -> RemoteMachineModel {
        let (channel, decoder, clock, asked) = (channel, decoder, clock, asked)
        let model = RemoteMachineModel(
            machine: RemoteMachine(
                id: VirtualMachineID(), name: "win", state: state, system: system, engine: engine,
                acceleratedGraphics: acceleratedGraphics),
            on: "Studio",
            connection: RemoteMachineModel.Connection(
                open: {
                    if let refusing { throw refusing }
                    asked.opens.withLock { $0 += 1 }
                    return asked.nextChannel.withLock { $0 } ?? channel
                }, decoder: decoder,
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
                }),
            timing: RemoteMachineModel.Timing(alive: .seconds(5), tick: .seconds(3600)),
            now: { clock.now.withLock { $0 } })
        model.bounds = ViewRect(x: 0, y: 0, width: 1000, height: 625)
        model.onStall = stalled
        return model
    }

    static func frame(
        _ sequence: UInt64, epoch: UInt32 = 1, display: ViewPixels = display, mode: ViewPixels = display,
        key: Bool = false
    ) -> ViewMessage {
        .frame(
            ViewFrame(
                sequence: sequence, epoch: DisplayEpoch(rawValue: epoch), display: display, mode: mode,
                isKeyFrame: key, data: Data([0, 0, 0, 1, 0x65])))
    }

    // Opened, with a mark and a first frame admitted.
    func showing(_ model: RemoteMachineModel) async throws {
        await model.open()
        channel.workerSends(.mark(milliseconds: 0))
        channel.workerSends(.stream(ViewStreamFormat(size: Self.display, parameterSets: Data([1]))))
        channel.workerSends(Self.frame(1, key: true))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            model.picture != nil && model.takesInput
        }
    }

    var inputs: [ViewInputItem] {
        channel.writtenToWorker.compactMap { if case .input(let item) = $0 { item } else { nil } }
    }

    @Test func aFrameIsAcknowledgedOnceAdmittedAndIsWhatPointsAreMadeOn() async throws {
        let model = model()
        try await showing(model)
        #expect(model.phase == .showing)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            channel.writtenToWorker.contains(.ack(sequence: 1, dropped: false))
        }
        #expect(model.picture == .init(epoch: DisplayEpoch(rawValue: 1), display: Self.display, mode: Self.display))

        clock.advance(.seconds(5))
        model.tick()
        #expect(channel.writtenToWorker.last == .alive, "alive while nothing new shows")
    }

    @Test func stampsEachItemWithTheNewestMarkReadAndTakesNoInputBeforeTheFirst() async throws {
        let model = model()
        await model.open()
        model.key(.down(.a))
        #expect(!model.takesInput && inputs.isEmpty, "no input before the first mark")
        channel.workerSends(.mark(milliseconds: 250))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.takesInput }
        model.key(.down(.a))
        model.key(.up(.a))
        #expect(inputs.map(\.after) == [250, 250] && inputs.map(\.sequence) == [1, 2])

        // A full window: 48 more key changes at 60 ms, then moves wait unsent and the newer replaces the older.
        for index in 0..<48 {
            model.key(index.isMultiple(of: 2) ? .down(.b) : .up(.b))
        }
        #expect(inputs.count == 50)
        channel.workerSends(.stream(ViewStreamFormat(size: Self.display, parameterSets: Data([1]))))
        channel.workerSends(Self.frame(1, key: true))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.picture != nil }
        model.pointer(.move, x: 10, y: 10)
        channel.workerSends(.mark(milliseconds: 500))
        try await Task.sleep(for: .milliseconds(20))
        model.pointer(.move, x: 20, y: 20)
        #expect(inputs.count == 50)
        channel.workerSends(.inputDone(through: 50))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { inputs.count == 51 }
        let move = try #require(inputs.last)
        #expect(move.after == 500, "the replacing move takes the newer move's mark")
        #expect(move.input == .move(to: ViewPoint(epoch: DisplayEpoch(rawValue: 1), x: 38, y: 38)))
    }

    @Test func distinctKeyPressesWithInputDoneWithheldEndTheViewAsInputStalled() async throws {
        let stalled = Mutex(0)
        let model = model(stalled: { stalled.withLock { $0 += 1 } })
        try await showing(model)
        for index in 0..<100 {
            model.key(index.isMultiple(of: 2) ? .down(.a) : .up(.a))
        }
        #expect(inputs.count == 50, "3,000 ms of 60 ms transitions out")
        #expect(model.isOpen, "and as much waits unsent")
        model.key(.down(.a))
        #expect(model.phase == .ended(.inputStalled))
        #expect(stalled.withLock { $0 } == 1, "capture stops")
        #expect(channel.isClosed)
        let written = channel.writtenToWorker.count
        model.key(.up(.a))
        #expect(channel.writtenToWorker.count == written, "nothing is sent after")
    }

    @Test func inputTypedSlowlyWithoutItsAnswerEndsTheViewAtTenSeconds() async throws {
        let model = model()
        try await showing(model)
        model.key(.down(.a))
        clock.advance(.seconds(9))
        model.tick()
        #expect(model.isOpen)
        model.key(.up(.a))
        clock.advance(.milliseconds(1001))
        model.tick()
        #expect(model.phase == .ended(.inputStalled))
    }

    @Test func moveOnlyTrafficWithInputDoneWithheldStaysBounded() async throws {
        let model = model()
        try await showing(model)
        for step in 0..<200 {
            model.pointer(.move, x: Double(step % 900), y: 100)
            clock.advance(.milliseconds(16))
        }
        #expect(inputs.count == 60, "60 moves of 50 ms out, the rest one unsent move")
        #expect(model.isOpen)
        clock.advance(.seconds(10))
        model.tick()
        #expect(model.phase == .ended(.inputStalled))
        #expect(inputs.count == 60)
    }

    @Test func aPressOutsideTheVideoIsNotSentAndMovesClampToItsEdge() async throws {
        let model = model()
        model.bounds = ViewRect(x: 0, y: 0, width: 1200, height: 625)
        try await showing(model)
        model.pointer(.press(.left), x: 50, y: 300)
        #expect(inputs.isEmpty, "the bars take no press")
        model.pointer(.move, x: 50, y: 300)
        model.pointer(.press(.left), x: 600, y: 312.5)
        model.pointer(.release(.left), x: 1190, y: 700)
        let epoch = DisplayEpoch(rawValue: 1)
        #expect(
            inputs.map(\.input) == [
                .move(to: ViewPoint(epoch: epoch, x: 0, y: 576)),
                .buttonDown(.left, at: ViewPoint(epoch: epoch, x: 960, y: 600)),
                .buttonUp(.left, at: ViewPoint(epoch: epoch, x: 1919, y: 1199)),
            ])
    }

    @Test func aTrackpadsScrollEventsGoAsOneItemBeforeTheNextInput() async throws {
        let model = model()
        try await showing(model)
        for _ in 0..<10 {
            model.pointer(.scroll(deltaX: 0, deltaY: 0.5), x: 500, y: 312.5)
        }
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { inputs.count == 1 }
        let epoch = DisplayEpoch(rawValue: 1)
        #expect(inputs.first?.input == .scroll(at: ViewPoint(epoch: epoch, x: 960, y: 600), deltaX: 0, deltaY: 5))
        model.pointer(.scroll(deltaX: 1, deltaY: 0), x: 500, y: 312.5)
        model.key(.down(.a))
        #expect(
            inputs.dropFirst().map(\.input) == [
                .scroll(at: ViewPoint(epoch: epoch, x: 960, y: 600), deltaX: 1, deltaY: 0), .keyDown(.a),
            ], "a waiting scroll goes before the input after it")
    }

    @Test func heldAndCoalescedInputKeepsThePointAndEpochItWasMadeWith() async throws {
        let model = model()
        try await showing(model)
        for index in 0..<50 {
            model.key(index.isMultiple(of: 2) ? .down(.a) : .up(.a))
        }
        model.pointer(.press(.left), x: 500, y: 312.5)
        // A frame of a new epoch at another size and encoded size comes before the press goes.
        let smaller = ViewPixels(width: 1280, height: 800)
        channel.workerSends(.stream(ViewStreamFormat(size: smaller, parameterSets: Data([2]))))
        channel.workerSends(Self.frame(2, epoch: 2, display: smaller, mode: smaller, key: true))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            model.picture?.epoch == DisplayEpoch(rawValue: 2)
        }
        channel.workerSends(.inputDone(through: 50))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { inputs.count == 51 }
        #expect(
            inputs.last?.input == .buttonDown(.left, at: ViewPoint(epoch: DisplayEpoch(rawValue: 1), x: 960, y: 600)))
    }

    @Test func aHeldViewClearsOnlyAtResumed() async throws {
        let model = model(system: .macOS)
        try await showing(model)
        channel.workerSends(.held(.locked))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.phase == .held(.locked) }
        #expect(model.heldExplanation?.problem.description.contains("locked") == true)
        #expect(model.heldOffersSignIn)
        channel.workerSends(Self.frame(2, key: true))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            channel.writtenToWorker.contains(.ack(sequence: 2, dropped: false))
        }
        #expect(model.phase == .held(.locked), "a frame or a key frame while held keeps the reason")
        channel.workerSends(.resumed)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.phase == .showing }
        #expect(!model.heldOffersSignIn)
    }

    @Test func theWorkersEndAndAMalformedMessageEndTheView() async throws {
        let model = model()
        try await showing(model)
        channel.workerSends(.ended(.machineStopped))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.phase == .ended(.machineStopped) }
        #expect(channel.isClosed && !model.isOpen)

        let other = FakeViewChannel()
        let second = RemoteMachineModel(
            machine: model.machine, on: "Studio",
            connection: RemoteMachineModel.Connection(
                open: { other }, decoder: FakeFrameDecoder(admitting: true), signIn: { _ in .verified },
                control: { _ in }, sessionUndo: { nil }, undoAgentSession: { _, _ in }, power: { _ in }))
        await second.open()
        other.workerSends(.ack(sequence: 1, dropped: false))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { second.phase == .ended(.malformed) }
    }

    @Test func aRefusalSaysWhyAndOpenAgainOpensANewView() async throws {
        let model = model(refusing: .remoteViewUnavailable(machine: "win", reason: .tooManyViews))
        await model.open()
        guard case .refused(let explanation) = model.phase else {
            Issue.record("\(model.phase)")
            return
        }
        #expect(explanation.problem.description.contains("2 places"))
        #expect(!model.canSignIn && !model.takesInput)
    }

    @Test func takeControlAndResumeAgentFollowTheLeaseTheWorkerSends() async throws {
        let model = model()
        try await showing(model)
        #expect(!model.canTakeControl && !model.canResumeAgent)
        channel.workerSends(.lease(ControlSummary(holder: "“codex”", name: "codex", isPaused: false)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.canTakeControl }
        await model.takeControl()
        channel.workerSends(.lease(ControlSummary(holder: "“codex”", name: "codex", isPaused: true)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.canResumeAgent }
        #expect(!model.canTakeControl)
        await model.resumeAgent()
        #expect(asked.controls.withLock { $0 } == [.pause, .resume])

        asked.refusal.withLock { $0 = .remoteUnavailable("No agent drives win.") }
        await model.resumeAgent()
        guard case .refused(.resumeAgent, let text) = model.actionFailure else {
            Issue.record("\(String(describing: model.actionFailure))")
            return
        }
        #expect(text.contains("No agent drives win"))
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

    @Test func closingTheWindowClosesTheSocketAndTakesNoMoreInput() async throws {
        let model = model()
        try await showing(model)
        model.close()
        #expect(model.phase == .ended(.closed) && channel.isClosed)
        model.key(.down(.a))
        #expect(inputs.isEmpty)
    }

    // ADR-0085: drawn on the frame of the point's epoch, while the agent drives and the view shows.
    @Test func theAgentsPointerShowsOnTheFrameOfItsEpochWhileTheAgentDrives() async throws {
        let model = model()
        try await showing(model)
        let epoch = DisplayEpoch(rawValue: 1)
        channel.workerSends(.lease(ControlSummary(holder: "“codex”", name: "codex", isPaused: false)))
        channel.workerSends(.agentPointer(ViewPoint(epoch: epoch, x: 960, y: 600)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.agentPointerPlace != nil }
        // The pixel's centre, through the video's 1000 by 625 points.
        let place = try #require(model.agentPointerPlace)
        #expect(abs(place.x - 960.5 / 1.92) < 0.001 && abs(place.y - 600.5 / 1.92) < 0.001)

        channel.workerSends(.agentPointer(ViewPoint(epoch: DisplayEpoch(rawValue: 2), x: 960, y: 600)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            model.agentPointer?.epoch == DisplayEpoch(rawValue: 2)
        }
        #expect(model.agentPointerPlace == nil, "another epoch than the frame shown")

        channel.workerSends(.agentPointer(ViewPoint(epoch: epoch, x: 0, y: 0)))
        channel.workerSends(.held(.locked))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.phase == .held(.locked) }
        #expect(model.agentPointerPlace == nil, "a held view shows none")
        channel.workerSends(.resumed)
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.agentPointerPlace != nil }
        let corner = try #require(model.agentPointerPlace)
        #expect(abs(corner.x - 0.5 / 1.92) < 0.001 && abs(corner.y - 0.5 / 1.92) < 0.001)

        channel.workerSends(.lease(ControlSummary(holder: "“codex”", name: "codex", isPaused: true)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { model.lease?.isPaused == true }
        #expect(model.agentPointerPlace == nil, "the person has the machine")
    }

    // ADR-0077 point 10: the snapshot goes back only once the person confirmed it.
    @Test func endAndUndoAgentSessionFollowTheLeaseAndUndoAsksThePersonFirst() async throws {
        let model = model()
        try await showing(model)
        #expect(!model.canEndAgentSession && !model.canUndoAgentSession)
        await model.endAgentSession()
        #expect(asked.controls.withLock { $0 }.isEmpty, "no agent, nothing to end")
        channel.workerSends(.lease(ControlSummary(holder: "“codex”", name: "codex", isPaused: true)))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            model.canEndAgentSession && model.canUndoAgentSession
        }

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
        #expect(text.contains("The machine is busy"))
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

        channel.workerSends(.ended(.machineStopped))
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
        #expect(text.contains("The volume is gone"))
        #expect(asked.opens.withLock { $0 } == 1, "a refused start opens nothing")

        asked.refusal.withLock { $0 = nil }
        let next = FakeViewChannel()
        asked.nextChannel.withLock { $0 = next }
        await model.start()
        #expect(asked.powers.withLock { $0 } == [.shutDown, .start, .start])
        #expect(asked.opens.withLock { $0 } == 2 && model.phase == .opening, "the view opens again")
        next.workerSends(.mark(milliseconds: 0))
        next.workerSends(.stream(ViewStreamFormat(size: Self.display, parameterSets: Data([1]))))
        next.workerSends(Self.frame(1, key: true))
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
        #expect(
            inputs.map(\.input) == [
                .keyDown(.control), .keyDown(.option), .keyDown(.forwardDelete), .keyUp(.forwardDelete),
                .keyUp(.option), .keyUp(.control),
            ])
        model.send(.windowsKey)
        #expect(inputs.dropFirst(6).map(\.input) == [.keyDown(.command), .keyUp(.command)])

        model.update(RemoteMachine(id: model.machine.id, name: "win", state: .paused, system: .windows))
        #expect(!model.canSendKeys)
        model.send(.altTab)
        #expect(inputs.count == 8, "a paused machine takes no keys")

        let linux = self.model(system: .linux, engine: nil)
        #expect(linux.sendKeys == SendKeys.groups(for: .linux, keyboard: .framework))
        #expect(linux.lackingKeys.isEmpty, "without its engine, only the keys both engines take")

        let accelerated = self.model(system: .linux, engine: .virtualization, acceleratedGraphics: true)
        #expect(accelerated.sendKeys == SendKeys.groups(for: .linux, keyboard: .everyKey))
        #expect(accelerated.lackingKeys.contains(.printScreen), "the guest agent's keyboard has every key")
    }
}
