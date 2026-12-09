import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// A view's messages, the rule that places a guest's image in its display, and the input bounds on both Macs
// (ADR-0174).
@Suite struct RemoteViewTests {
    let epoch = DisplayEpoch(rawValue: 0x5E0C_9B21)
    let display = ViewPixels(width: 1280, height: 800)

    var everyMessage: [ViewMessage] {
        let point = ViewPoint(epoch: epoch, x: 640, y: 400)
        return [
            .stream(ViewStreamFormat(size: display, parameterSets: Data([1, 0x64, 0, 0x1F]))),
            .frame(
                ViewFrame(
                    sequence: 7, epoch: epoch, display: display, mode: ViewPixels(width: 1024, height: 768),
                    isKeyFrame: true, data: Data(repeating: 9, count: 300))),
            .mark(milliseconds: 1_250), .inputDone(through: 41), .agentPointer(point), .agentPointer(nil),
            .lease(ControlSummary(holder: "“claude-code” by Anthropic PBC", name: "claude-code", isPaused: true)),
            .lease(nil), .held(.screenRecordingNotAllowed), .resumed, .ended(.inputOverflow),
            .ack(sequence: 7, dropped: true), .alive, .keyFrame,
            .input(ViewInputItem(sequence: 1, after: 250, input: .keyDown(.a))),
            .input(ViewInputItem(sequence: 2, after: 250, input: .keyUp(.digit1))),
            .input(ViewInputItem(sequence: 3, after: 500, input: .buttonDown(.right, at: point))),
            .input(ViewInputItem(sequence: 4, after: 500, input: .buttonUp(.forward, at: point))),
            .input(ViewInputItem(sequence: 5, after: 500, input: .move(to: point))),
            .input(ViewInputItem(sequence: 6, after: 750, input: .scroll(at: point, deltaX: -0.5, deltaY: 3))),
            .input(ViewInputItem(sequence: 7, after: 750, input: .text("héllo, world"))),
        ]
    }

    @Test func everyMessageWritesBackAsItself() throws {
        for message in everyMessage {
            #expect(try ViewMessage.decode(message.encoded, from: message.direction) == message, "\(message)")
        }
        #expect(Set(everyMessage.map(\.type)).count == 13)
    }

    @Test func aMessageOfTheOtherDirectionIsRefused() {
        #expect(throws: ViewMessage.Problem.wrongDirection) {
            try ViewMessage.decode(ViewMessage.alive.encoded, from: .toViewer)
        }
        #expect(throws: ViewMessage.Problem.wrongDirection) {
            try ViewMessage.decode(ViewMessage.resumed.encoded, from: .toWorker)
        }
    }

    @Test func fieldsOutsideTheirBoundsAreMalformed() {
        let refused: [Data] = [
            message(0x07, [0]),  // no reason 0
            message(0x09, [99]),
            message(0x08, [0]),  // resumed with a byte
            message(0x41, bytes(UInt64(1)) + [2]),
            message(0x44, bytes(UInt64(0)) + bytes(UInt64(0)) + [1, 1] + Array("a".utf8)),  // sequence 0
            message(0x44, bytes(UInt64(1)) + bytes(UInt64(0)) + [1, 3] + Array("aaa".utf8)),  // no such key
            message(0x44, bytes(UInt64(1)) + bytes(UInt64(0)) + [5] + bytes(UInt32(1)) + bytes(UInt16(8192)) + [0, 0]),
            message(0x44, bytes(UInt64(1)) + bytes(UInt64(0)) + [3, 9] + bytes(UInt32(1)) + [0, 0, 0, 0]),
            message(0x44, bytes(UInt64(1)) + bytes(UInt64(0)) + [7]),  // empty text
            message(0x44, bytes(UInt64(1)) + bytes(UInt64(0)) + [7] + Array(String(repeating: "a", count: 33).utf8)),
            message(0x44, bytes(UInt64(1)) + bytes(UInt64(0)) + [7] + Array(String(repeating: "é", count: 16).utf8)),
            message(0x44, bytes(UInt64(1)) + bytes(UInt64(0)) + [7] + Array("a\u{7}".utf8)),
            message(0x02, bytes(UInt64(1)) + bytes(UInt32(1)) + size(1280, 800) + size(32, 800) + [1, 0]),
            message(0x02, bytes(UInt64(1)) + bytes(UInt32(1)) + size(1280, 800) + size(1280, 800) + [2, 0]),
            message(0x02, bytes(UInt64(1)) + bytes(UInt32(1)) + size(1280, 800) + size(1280, 800) + [1]),
            message(0x01, size(1280, 800)),  // no parameter sets
            message(0x06, [3]),
            message(0x77, []),
        ]
        for data in refused {
            #expect(throws: ViewMessage.Problem.self, "\(Array(data))") {
                try ViewMessage.decode(data, from: data[data.startIndex] < 0x40 ? .toViewer : .toWorker)
            }
        }
        // 95 key changes is the most one piece of text takes.
        let heavy = String(repeating: "é", count: 15) + "aaaaa"
        #expect(InputAction.estimatedKeyChanges(typing: heavy) == 100)
        #expect(!RemoteInput.text(heavy).isWithinBounds)
    }

    @Test func aReaderTakesMessagesAsTheyArriveAndRefusesALengthPastTheCapFromItsHeader() throws {
        var reader = ViewMessageReader(direction: .toViewer)
        let arriving = ViewMessage.mark(milliseconds: 5).encoded + ViewMessage.inputDone(through: 3).encoded
        for byte in arriving.prefix(7) { reader.append(Data([byte])) }
        #expect(try reader.next() == nil)
        reader.append(arriving.dropFirst(7))
        #expect(try reader.next() == .mark(milliseconds: 5))
        #expect(try reader.next() == .inputDone(through: 3))
        #expect(try reader.next() == nil)

        var flooded = ViewMessageReader(direction: .toViewer)
        flooded.append(Data([0x02]) + Data(bytes(UInt32(ViewMessage.maximumPayload + 1))))
        #expect(throws: ViewMessage.Problem.tooLarge) { try flooded.next() }
        #expect(throws: ViewMessage.Problem.malformed) {
            try ViewMessage.decode(ViewMessage.alive.encoded + Data([0]), from: .toWorker)
        }
    }

    @Test func reasonsHaveOneCodeEachAndOnlyTheGuestsComeFromTheGuest() {
        let codes = RemoteViewReason.allCases.map(\.code)
        #expect(Set(codes).count == codes.count)
        #expect(RemoteViewReason.allCases.allSatisfy { RemoteViewReason(code: $0.code) == $0 })
        #expect(
            RemoteViewReason.allCases.filter { !$0.isGuests } == [
                .notRunning, .tooManyViews, .agentNotUp, .agentTooOld, .encoderUnavailable,
            ])
        #expect(Set(RemoteViewEnd.allCases.map(\.code)).count == RemoteViewEnd.allCases.count)
    }

    // A view's input is the person's by place; only text is typed, on the guest's layout, by the worker.
    @Test func aViewsInputIsTheActionAtTheDisplaysPixelAndOnlyPressesTakeControl() {
        let point = ViewPoint(epoch: DisplayEpoch(rawValue: 9), x: 10, y: 20)
        let at = DisplayPoint(x: 10, y: 20)
        #expect(RemoteInput.keyDown(.a).action == .keyDown(.a) && RemoteInput.keyUp(.a).action == .keyUp(.a))
        #expect(RemoteInput.buttonDown(.right, at: point).action == .buttonDown(.right, at: at))
        #expect(RemoteInput.move(to: point).action == .move(to: at))
        #expect(
            RemoteInput.scroll(at: point, deltaX: 0, deltaY: 2).action
                == .scroll(at: at, deltaX: 0, deltaY: 2, modifiers: []))
        #expect(RemoteInput.text("hi").action == .type("hi"))
        let presses: [RemoteInput] = [
            .keyDown(.a), .buttonDown(.left, at: point), .scroll(at: point, deltaX: 1, deltaY: 0), .text("a"),
        ]
        let others: [RemoteInput] = [.keyUp(.a), .buttonUp(.left, at: point), .move(to: point)]
        #expect(presses.allSatisfy(\.isPress) && !others.contains(where: \.isPress))
    }

    // The machine rides in the request's query, once, and nothing else of it is read.
    @Test func aViewsTargetNamesItsMachineOnce() {
        let target = DeviceProtocol.viewTarget(machine: "dev box/2")
        #expect(target.hasPrefix("/v1/view?machine="))
        #expect(DeviceProtocol.viewMachine(of: target) == "dev box/2")
        #expect(RemoteDialRoute.view(machine: "dev").target == "/v1/view?machine=dev")
        #expect(RemoteDialRoute.events.target == "/v1/events")
        for wrong in [
            "/v1/view", "/v1/view?machine=", "/v1/view?other=dev", "/v1/events?machine=dev",
            "/v1/view?machine=a&machine=b", "/v1/view?machine=" + String(repeating: "a", count: 257),
        ] {
            #expect(DeviceProtocol.viewMachine(of: wrong) == nil, "\(wrong)")
        }
    }

    @Test func aViewsOpeningAndASignInAreDeviceFramesWithinBounds() throws {
        let opened = DeviceViewControl.opened(host: "Studio")
        #expect(try DeviceFrames.viewControl(DeviceFrames.encode(opened)) == opened)
        let refused = DeviceViewControl.refused(
            DeviceRefusal(code: "remoteViewUnavailable", message: "dev", viewReason: .tooManyViews))
        #expect(try DeviceFrames.viewControl(DeviceFrames.encode(refused)) == refused)
        #expect(throws: DeviceFrames.Problem.outOfBounds) {
            try DeviceFrames.viewControl(DeviceFrames.encode(DeviceViewControl.opened(host: "")))
        }
        let signIn = DeviceEventRequest.signIn(machine: "win", assumingLocked: true)
        #expect(try DeviceFrames.eventRequest(DeviceFrames.encode(signIn)) == signIn)
        #expect(throws: DeviceFrames.Problem.outOfBounds) {
            try DeviceFrames.eventRequest(
                DeviceFrames.encode(DeviceEventRequest.signIn(machine: "", assumingLocked: false)))
        }
        let signedIn = DeviceEvent.signedIn(machine: "win", status: .verified, failure: nil)
        #expect(try DeviceFrames.event(DeviceFrames.encode(signedIn)) == signedIn)
        let control = DeviceEventRequest.control(machine: "win", change: .pause)
        #expect(try DeviceFrames.eventRequest(DeviceFrames.encode(control)) == control)
        #expect(throws: DeviceFrames.Problem.outOfBounds) {
            try DeviceFrames.eventRequest(DeviceFrames.encode(DeviceEventRequest.control(machine: "", change: .resume)))
        }
        let controlled = DeviceEvent.controlled(machine: "win", change: .resume, failure: "No agent drives win.")
        #expect(try DeviceFrames.event(DeviceFrames.encode(controlled)) == controlled)
    }

    @Test func aPairedMacsSessionAndPowerRequestsAreDeviceFramesWithinBounds() throws {
        let snapshot = UUID()
        let requests: [DeviceEventRequest] =
            [
                .control(machine: "win", change: .end), .sessionUndo(machine: "win"),
                .undoAgentSession(machine: "win", expecting: snapshot),
            ] + RemoteMachinePower.allCases.map { .power(machine: "win", action: $0) }
        for request in requests {
            #expect(try DeviceFrames.eventRequest(DeviceFrames.encode(request)) == request)
        }
        for empty: DeviceEventRequest in [
            .sessionUndo(machine: ""), .undoAgentSession(machine: "", expecting: snapshot),
            .power(machine: "", action: .start), .power(machine: String(repeating: "a", count: 257), action: .suspend),
        ] {
            #expect(throws: DeviceFrames.Problem.outOfBounds) {
                try DeviceFrames.eventRequest(DeviceFrames.encode(empty))
            }
        }

        let undo = RemoteSessionUndo(
            snapshot: snapshot, createdAt: Date(timeIntervalSince1970: 2_000_000_000), agent: "claude-code",
            savedFirst: .nothing(.volumeLow(path: "/Volumes/VMs", resumesAt: 1 << 30)))
        let changed = DeviceRefusal(code: "sessionSnapshotChanged", message: "win has a newer session snapshot.")
        let events: [DeviceEvent] = [
            .controlled(machine: "win", change: .end, failure: nil),
            .sessionUndo(machine: "win", undo: undo, failure: nil),
            .sessionUndo(machine: "win", undo: nil, failure: nil),
            .sessionUndo(machine: "win", undo: nil, failure: "No machine is named win."),
            .undone(machine: "win", snapshot: snapshot, failure: nil),
            .undone(machine: "win", snapshot: snapshot, failure: changed),
            .powered(machine: "win", action: .shutDown, failure: "win isn't running."),
        ]
        for event in events {
            #expect(try DeviceFrames.event(DeviceFrames.encode(event)) == event)
        }
        var long = undo
        long.agent = String(repeating: "a", count: 1025)
        var deepPath = undo
        deepPath.savedFirst = .nothing(.volumeFull(path: String(repeating: "/a", count: 2049)))
        for wrong: DeviceEvent in [
            .sessionUndo(machine: "win", undo: undo, failure: "both"),
            .sessionUndo(machine: "win", undo: long, failure: nil),
            .sessionUndo(machine: "win", undo: deepPath, failure: nil),
            .undone(
                machine: "win", snapshot: snapshot,
                failure: DeviceRefusal(code: "", message: String(repeating: "m", count: 2049))),
            .powered(machine: "win", action: .start, failure: String(repeating: "f", count: 2049)),
        ] {
            #expect(throws: DeviceFrames.Problem.outOfBounds) { try DeviceFrames.event(DeviceFrames.encode(wrong)) }
        }
    }

    // So the fuzzer starts from every kind.
    @Test func everyDeviceMessageSeedIsAFrame() {
        for seed in DeviceMessageFuzz.target.seeds {
            let data = Data(seed.bytes)
            let read =
                (try? DeviceFrames.event(data)) != nil || (try? DeviceFrames.eventRequest(data)) != nil
                || (try? DeviceFrames.viewControl(data)) != nil || (try? DeviceFrames.mcpControl(data)) != nil
                || DeviceFrames.isMCPLine(data)
            #expect(read, "\(seed.label)")
        }
    }

    @Test func aNameTooLongForTheWireLosesItsEnd() throws {
        let long = String(repeating: "é", count: 600)
        let message = ViewMessage.lease(ControlSummary(holder: long, name: "a", isPaused: false))
        guard case .lease(let control?) = try ViewMessage.decode(message.encoded, from: .toViewer) else {
            Issue.record("not a lease")
            return
        }
        #expect(control.holder.utf8.count <= 1024 && long.hasPrefix(control.holder))
    }

    // MARK: - Geometry

    @Test func aModeOfTheDisplaysAspectFillsItAndAnotherIsCentredAtAspectFit() {
        #expect(
            ViewGeometry.placement(mode: ViewPixels(width: 2560, height: 1600), display: display)
                == ViewRect(x: 0, y: 0, width: 1280, height: 800))
        // A console that kept 1024 x 768 after a resize to 1280 x 800 is pillarboxed.
        let kept = ViewGeometry.placement(mode: ViewPixels(width: 1024, height: 768), display: display)
        #expect(abs(kept.width - 1066.67) < 0.01 && kept.height == 800 && abs(kept.x - 106.67) < 0.01 && kept.y == 0)
        // And letterboxed in a taller display.
        let tall = ViewGeometry.placement(
            mode: ViewPixels(width: 1024, height: 768), display: ViewPixels(width: 1024, height: 1024))
        #expect(tall == ViewRect(x: 0, y: 128, width: 1024, height: 768))
    }

    @Test func aPointInTheVideoIsTheDisplayPixelUnderItWhateverTheVideosScale() {
        let mode = ViewPixels(width: 1024, height: 768)
        let placement = ViewGeometry.placement(mode: mode, display: display)
        // The video at half the mode's size in a window that letterboxes it.
        let video = ViewGeometry.video(mode: mode, in: ViewRect(x: 0, y: 0, width: 512, height: 500))
        #expect(video == ViewRect(x: 0, y: 58, width: 512, height: 384))
        let topLeft = ViewGeometry.displayPoint(x: 0, y: 58, video: video, placement: placement, display: display)
        let bottomRight = ViewGeometry.displayPoint(
            x: 511.99, y: 441.99, video: video, placement: placement, display: display)
        #expect(topLeft == DisplayPoint(x: 106, y: 0))
        #expect(bottomRight == DisplayPoint(x: 1173, y: 799))
        // A drag past the video stops at its edge.
        let past = ViewGeometry.clampedDisplayPoint(
            x: 900, y: -40, video: video, placement: placement, display: display)
        #expect(past == DisplayPoint(x: 1173, y: 0))
        // The agent's pointer the other way: a pixel in the bars draws at the video's edge.
        let inBar = ViewGeometry.videoPoint(of: DisplayPoint(x: 10, y: 400), video: video, placement: placement)
        #expect(inBar.x == 0 && abs(inBar.y - 250.24) < 0.01)
    }

    // MARK: - Input

    @Test func allowancesCountTheHandoverThePaceAndTheLayout() {
        let point = ViewPoint(epoch: epoch, x: 1, y: 1)
        #expect(ViewInputAllowance.of(.keyDown(.a)) == .milliseconds(60))
        #expect(ViewInputAllowance.of(.move(to: point)) == .milliseconds(50))
        #expect(
            ViewInputAllowance.of(.buttonDown(.left, at: point)) + ViewInputAllowance.of(.buttonUp(.left, at: point))
                == .milliseconds(120))
        let heaviest = String(repeating: "é", count: 15) + "a"
        #expect(InputAction.estimatedKeyChanges(typing: heaviest) == 92)
        #expect(ViewInputAllowance.of(.text(heaviest)) <= ViewInputAllowance.window)
    }

    @Test func textGoesInPiecesWithinTheBounds() throws {
        let text = String(repeating: "abcdé", count: 20)
        let pieces = try #require(RemoteInput.pieces(of: text))
        #expect(pieces.joined() == text)
        #expect(pieces.allSatisfy { RemoteInput.text($0).isWithinBounds })
        #expect(RemoteInput.pieces(of: "a\u{1B}") == nil)
    }

    func item(_ sequence: UInt64, _ input: RemoteInput, after: UInt64 = 0) -> ViewInputItem {
        ViewInputItem(sequence: sequence, after: after, input: input)
    }

    @Test func theWorkersQueueGoesOneAtATimeAndSaysWhatIsDone() {
        let point = ViewPoint(epoch: epoch, x: 1, y: 1)
        var queue = ViewInputQueue()
        #expect(queue.receive(item(1, .keyDown(.a)), bytes: 20, newestMark: 0) == .accepted)
        #expect(queue.receive(item(2, .move(to: point)), bytes: 20, newestMark: 0) == .accepted)
        #expect(queue.receive(item(3, .move(to: point)), bytes: 20, newestMark: 0) == .accepted)
        #expect(queue.waitingCount == 2, "the second move replaced the first")
        #expect(queue.doneThrough == 0)
        #expect(queue.next() == item(1, .keyDown(.a)))
        #expect(queue.next() == nil, "one item in flight at a time")
        queue.finished()
        #expect(queue.doneThrough == 2, "the replaced move is done")
        #expect(queue.next() == item(3, .move(to: point)))
        queue.finished()
        #expect(queue.doneThrough == 3 && queue.isEmpty)
        // A gap, an `after` going back, or one past the newest mark closes the view.
        #expect(queue.receive(item(5, .keyUp(.a)), bytes: 20, newestMark: 0) == .malformed)
        var marks = ViewInputQueue()
        #expect(marks.receive(item(1, .keyUp(.a), after: 500), bytes: 20, newestMark: 500) == .accepted)
        #expect(marks.receive(item(2, .keyUp(.a), after: 250), bytes: 20, newestMark: 500) == .malformed)
        var ahead = ViewInputQueue()
        #expect(ahead.receive(item(1, .keyUp(.a), after: 750), bytes: 20, newestMark: 500) == .malformed)
    }

    @Test func theWorkersQueueKeepsEachBoundOnItsOwn() {
        var byAllowance = ViewInputQueue()
        for sequence in 1...50 {
            #expect(byAllowance.receive(item(UInt64(sequence), .keyDown(.a)), bytes: 20, newestMark: 0) == .accepted)
        }
        #expect(byAllowance.receive(item(51, .keyDown(.a)), bytes: 20, newestMark: 0) == .overflow)

        var byBytes = ViewInputQueue()
        #expect(byBytes.receive(item(1, .keyDown(.a)), bytes: 16 * 1024, newestMark: 0) == .accepted)
        #expect(byBytes.receive(item(2, .keyDown(.a)), bytes: 1, newestMark: 0) == .overflow)
    }

    @Test func theViewerTakesNoInputBeforeTheFirstMarkAndHoldsItsWindows() {
        let point = ViewPoint(epoch: epoch, x: 1, y: 1)
        var viewer = ViewerInput()
        #expect(viewer.make(.keyDown(.a), at: .zero) == .notReady)
        #expect(viewer.read(mark: 250) == true)
        for _ in 0..<50 { #expect(viewer.make(.keyDown(.a), at: .milliseconds(10)) == .accepted) }
        let sent = viewer.sendable()
        #expect(sent.count == 50 && sent.first?.sequence == 1 && sent.last?.sequence == 50)
        #expect(sent.allSatisfy { $0.after == 250 })
        // The window is full: what the person does next waits, and a move replaces the move at the tail.
        #expect(viewer.make(.move(to: point), at: .milliseconds(20)) == .accepted)
        #expect(viewer.make(.move(to: point), at: .milliseconds(30)) == .accepted)
        #expect(viewer.waiting == 1)
        #expect(viewer.sendable().isEmpty)
        #expect(viewer.done(through: 10) == true)
        #expect(viewer.sendable().map(\.sequence) == [51])
        #expect(viewer.done(through: 52) == false, "the worker can't be done with what wasn't sent")
        #expect(viewer.read(mark: 100) == false, "marks never go back")
    }

    @Test func theViewerStallsOnInputPast10SecondsOrPastWhatMayWait() {
        var viewer = ViewerInput()
        _ = viewer.read(mark: 0)
        #expect(viewer.make(.keyDown(.a), at: .zero) == .accepted)
        _ = viewer.sendable()
        #expect(!viewer.isStalled(at: .seconds(10)))
        #expect(viewer.isStalled(at: .milliseconds(10_001)))
        #expect(viewer.done(through: 1) == true)
        #expect(!viewer.isStalled(at: .seconds(60)))

        var full = ViewerInput()
        _ = full.read(mark: 0)
        for _ in 0..<50 { _ = full.make(.keyDown(.a), at: .zero) }
        _ = full.sendable()
        for _ in 0..<50 { #expect(full.make(.keyDown(.b), at: .zero) == .accepted) }
        #expect(full.make(.keyDown(.c), at: .zero) == .stalled)
    }

    // MARK: - Output

    @Test func outputKeepsTwoFramesAndOneOfEachSmallMessageTheNewestWins() {
        var output = ViewOutput()
        let frame = { (sequence: UInt64) in
            ViewMessage.frame(
                ViewFrame(
                    sequence: sequence, epoch: epoch, display: display, mode: display, isKeyFrame: false,
                    data: Data([1])))
        }
        let stream = ViewMessage.stream(ViewStreamFormat(size: display, parameterSets: Data([1])))
        #expect(output.put(stream) == true)
        #expect(output.put(frame(1)) == true)
        #expect(output.put(frame(2)) == true)
        #expect(output.put(frame(3)) == false)
        #expect(output.put(.inputDone(through: 1)) == true)
        #expect(output.put(.inputDone(through: 4)) == true)
        #expect(output.put(.held(.locked)) == true)
        #expect(output.put(.resumed) == true)
        #expect(output.put(.alive) == false)
        var written: [ViewMessage] = []
        while let next = output.next() { written.append(next) }
        #expect(written == [.inputDone(through: 4), .resumed, stream, frame(1), frame(2)])

        #expect(output.put(.mark(milliseconds: 1)) == true)
        #expect(output.put(.ended(.inputStalled)) == true)
        #expect(output.put(.mark(milliseconds: 2)) == false)
        #expect(output.next() == .ended(.inputStalled))
        #expect(output.next() == nil)
    }

    // MARK: - Helpers

    func message(_ type: UInt8, _ payload: [UInt8]) -> Data {
        Data([type] + bytes(UInt32(payload.count)) + payload)
    }

    func bytes<Value: FixedWidthInteger>(_ value: Value) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian) { Array($0) }
    }

    func size(_ width: UInt16, _ height: UInt16) -> [UInt8] {
        bytes(width) + bytes(height)
    }
}
