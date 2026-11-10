import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Synchronization
import Testing

// A machine on a paired Mac in a window of this Mac: frames acknowledged once admitted, holds, the person's input
// within the viewer's bounds and on the newest admitted frame, and Sign In and control on the other Mac (ADR-0174
// points 7, 11 and 12).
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
    }

    let channel = FakeViewChannel()
    let decoder = FakeFrameDecoder(admitting: true)
    let clock = Clock()
    let asked = Asked()

    func model(
        system: GuestOperatingSystem = .windows, refusing: ServiceError? = nil, stalled: (() -> Void)? = nil
    ) -> RemoteMachineModel {
        let (channel, decoder, clock, asked) = (channel, decoder, clock, asked)
        let model = RemoteMachineModel(
            machine: RemoteMachine(id: VirtualMachineID(), name: "win", state: .running, system: system),
            on: "Studio",
            connection: RemoteMachineModel.Connection(
                open: {
                    if let refusing { throw refusing }
                    return channel
                }, decoder: decoder,
                signIn: { locked in
                    asked.signIns.withLock { $0.append(locked) }
                    if let refusal = asked.refusal.withLock({ $0 }) { throw refusal }
                    return asked.signInStatus.withLock { $0 }
                },
                control: { change in
                    asked.controls.withLock { $0.append(change) }
                    if let refusal = asked.refusal.withLock({ $0 }) { throw refusal }
                }),
            timing: RemoteMachineModel.Timing(alive: .seconds(5), tick: .seconds(3600)),
            now: { clock.now.withLock { $0 } })
        model.bounds = ViewRect(x: 0, y: 0, width: 1000, height: 625)
        model.onStall = stalled
        return model
    }

    func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition())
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
        try await until { model.picture != nil && model.takesInput }
    }

    var inputs: [ViewInputItem] {
        channel.writtenToWorker.compactMap { if case .input(let item) = $0 { item } else { nil } }
    }

    @Test func aFrameIsAcknowledgedOnceAdmittedAndIsWhatPointsAreMadeOn() async throws {
        let model = model()
        try await showing(model)
        #expect(model.phase == .showing)
        try await until { channel.writtenToWorker.contains(.ack(sequence: 1, dropped: false)) }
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
        try await until { model.takesInput }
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
        try await until { model.picture != nil }
        model.pointer(.move, x: 10, y: 10)
        channel.workerSends(.mark(milliseconds: 500))
        try await Task.sleep(for: .milliseconds(20))
        model.pointer(.move, x: 20, y: 20)
        #expect(inputs.count == 50)
        channel.workerSends(.inputDone(through: 50))
        try await until { inputs.count == 51 }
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
        try await until { inputs.count == 1 }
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
        try await until { model.picture?.epoch == DisplayEpoch(rawValue: 2) }
        channel.workerSends(.inputDone(through: 50))
        try await until { inputs.count == 51 }
        #expect(
            inputs.last?.input == .buttonDown(.left, at: ViewPoint(epoch: DisplayEpoch(rawValue: 1), x: 960, y: 600)))
    }

    @Test func aHeldViewClearsOnlyAtResumed() async throws {
        let model = model(system: .macOS)
        try await showing(model)
        channel.workerSends(.held(.locked))
        try await until { model.phase == .held(.locked) }
        #expect(model.heldExplanation?.problem.description.contains("locked") == true)
        #expect(model.heldOffersSignIn)
        channel.workerSends(Self.frame(2, key: true))
        try await until { channel.writtenToWorker.contains(.ack(sequence: 2, dropped: false)) }
        #expect(model.phase == .held(.locked), "a frame or a key frame while held keeps the reason")
        channel.workerSends(.resumed)
        try await until { model.phase == .showing }
        #expect(!model.heldOffersSignIn)
    }

    @Test func theWorkersEndAndAMalformedMessageEndTheView() async throws {
        let model = model()
        try await showing(model)
        channel.workerSends(.ended(.machineStopped))
        try await until { model.phase == .ended(.machineStopped) }
        #expect(channel.isClosed && !model.isOpen)

        let other = FakeViewChannel()
        let second = RemoteMachineModel(
            machine: model.machine, on: "Studio",
            connection: RemoteMachineModel.Connection(
                open: { other }, decoder: FakeFrameDecoder(admitting: true), signIn: { _ in .verified },
                control: { _ in }))
        await second.open()
        other.workerSends(.ack(sequence: 1, dropped: false))
        try await until { second.phase == .ended(.malformed) }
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
        try await until { model.canTakeControl }
        await model.takeControl()
        channel.workerSends(.lease(ControlSummary(holder: "“codex”", name: "codex", isPaused: true)))
        try await until { model.canResumeAgent }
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
}
