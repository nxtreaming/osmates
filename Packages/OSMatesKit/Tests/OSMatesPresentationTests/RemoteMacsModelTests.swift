import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0151 point 7.
@MainActor @Suite(.timeLimit(.minutes(1))) struct RemoteMacsModelTests {
    static let studio = RemoteMac(
        name: "Studio", fingerprint: DeviceFingerprint(spki: Data("studio".utf8)), address: "studio.local",
        pairedAt: .now)
    let channel = FakeLineChannel()

    func model(alerts: RemoteMacsModel.Alerts = RemoteMacsModel.Alerts()) -> (
        RemoteMacsModel, Locked<[RemoteMacRequest]>
    ) {
        let asked = Locked<[RemoteMacRequest]>([])
        let channel = channel
        let model = RemoteMacsModel(
            devices: FakeRemoteDeviceService(devices: RemoteDevices(thisMac: nil, paired: [], reached: [Self.studio])),
            connect: { request in
                asked.withLock { $0.append(request) }
                return channel
            }, alerts: alerts,
            timing: RemoteMacsModel.Timing(devices: .milliseconds(20), retry: .milliseconds(20)))
        return (model, asked)
    }

    @Test func eachMacIsListedWithItsMachinesAndWhetherItCanBeReached() async throws {
        let (model, asked) = model()
        await model.reload()
        #expect(model.macs.map(\.name) == ["Studio"] && model.macs.first?.reachable == false)
        try await eventually(timeout: .seconds(10)) { !asked.withLock { $0 }.isEmpty }
        #expect(asked.withLock { $0.first } == RemoteMacRequest(mac: Self.studio.id.rawValue, route: .events))

        let machine = RemoteMachine(
            id: VirtualMachineID(), name: "windows", state: .running, system: .windows,
            control: ControlSummary(holder: "“claude-code” by Anthropic PBC", name: "claude-code", isPaused: false))
        channel.deliver(DeviceFrames.encode(DeviceEvent.opened(host: "Studio")))
        channel.deliver(DeviceFrames.encode(DeviceEvent.machines([machine])))
        try await eventually(timeout: .seconds(10)) {
            model.macs.first?.machines == [machine] && model.macs.first?.reachable == true
        }

        channel.end()
        try await eventually(timeout: .seconds(10)) { model.macs.first?.reachable == false }
    }

    // A remote machine window's Sign In and Take Control go on the Mac's events and wait for that machine's answer.
    @Test func aRemoteWindowsSignInAndControlWaitForTheirAnswerOnTheMacsEvents() async throws {
        let (model, _) = model()
        await model.reload()
        try await eventually(timeout: .seconds(10)) { model.macs.first != nil }
        channel.deliver(DeviceFrames.encode(DeviceEvent.opened(host: "Studio")))
        try await eventually(timeout: .seconds(10)) { model.macs.first?.reachable == true }
        let machine = VirtualMachineID()
        let signingIn = Task { try await model.signIn(machine, on: Self.studio.id, assumingLocked: true) }
        let request = DeviceFrames.encode(DeviceEventRequest.signIn(machine: machine.description, assumingLocked: true))
        try await eventually(timeout: .seconds(10)) { channel.sent.contains(request) }
        channel.deliver(
            DeviceFrames.encode(DeviceEvent.signedIn(machine: "other", status: .verified, failure: nil)))
        channel.deliver(
            DeviceFrames.encode(DeviceEvent.signedIn(machine: machine.description, status: .failed, failure: nil)))
        #expect(try await signingIn.value == .failed, "the answer of its own machine")

        let pausing = Task { try await model.control(.pause, of: machine, on: Self.studio.id) }
        try await eventually(timeout: .seconds(10)) {
            channel.sent.contains(
                DeviceFrames.encode(DeviceEventRequest.control(machine: machine.description, change: .pause)))
        }
        channel.deliver(
            DeviceFrames.encode(
                DeviceEvent.controlled(machine: machine.description, change: .pause, failure: "No agent drives it.")))
        await #expect(throws: ServiceError.remoteUnavailable("No agent drives it.")) { try await pausing.value }

        // A cut connection gives up on what waits.
        let resuming = Task { try await model.control(.resume, of: machine, on: Self.studio.id) }
        try await eventually(timeout: .seconds(10)) {
            channel.sent.contains(
                DeviceFrames.encode(DeviceEventRequest.control(machine: machine.description, change: .resume)))
        }
        channel.end()
        await #expect(throws: ServiceError.self) { try await resuming.value }
    }

    // ADR-0077 point 10.
    @Test func aRemoteWindowsUndoAsksAgainAboutANewerSnapshotAndPowerWaitsForItsAnswer() async throws {
        let (model, _) = model()
        await model.reload()
        try await eventually(timeout: .seconds(10)) { model.macs.first != nil }
        channel.deliver(DeviceFrames.encode(DeviceEvent.opened(host: "Studio")))
        try await eventually(timeout: .seconds(10)) { model.macs.first?.reachable == true }
        let machine = VirtualMachineID()
        let name = machine.description

        let ending = Task { try await model.control(.end, of: machine, on: Self.studio.id) }
        try await eventually(timeout: .seconds(10)) {
            channel.sent.contains(DeviceFrames.encode(DeviceEventRequest.control(machine: name, change: .end)))
        }
        channel.deliver(DeviceFrames.encode(DeviceEvent.controlled(machine: name, change: .end, failure: nil)))
        try await ending.value

        let first = RemoteSessionUndo(
            snapshot: UUID(), createdAt: Date(timeIntervalSince1970: 2_000_000_000), agent: "claude-code",
            savedFirst: .wholeMachine)
        let newer = RemoteSessionUndo(
            snapshot: UUID(), createdAt: Date(timeIntervalSince1970: 2_000_000_600), agent: "codex", savedFirst: nil)
        let reading = Task { try await model.sessionUndo(of: machine, on: Self.studio.id) }
        try await eventually(timeout: .seconds(10)) {
            channel.sent.contains(DeviceFrames.encode(DeviceEventRequest.sessionUndo(machine: name)))
        }
        channel.deliver(DeviceFrames.encode(DeviceEvent.sessionUndo(machine: name, undo: first, failure: nil)))
        #expect(try await reading.value == first)

        let asked = Locked<[RemoteSessionUndo]>([])
        let undoing = Task {
            try await model.undoAgentSession(of: machine, on: Self.studio.id, from: first) { undo in
                asked.withLock { $0.append(undo) }
                return true
            }
        }
        try await eventually(timeout: .seconds(10)) {
            channel.sent.contains(
                DeviceFrames.encode(DeviceEventRequest.undoAgentSession(machine: name, expecting: first.snapshot)))
        }
        let changed = DeviceRefusal(
            code: ServiceError.EncodedCase.sessionSnapshotChanged.rawValue, message: "a newer session snapshot")
        channel.deliver(
            DeviceFrames.encode(DeviceEvent.undone(machine: name, snapshot: first.snapshot, failure: changed)))
        try await eventually(timeout: .seconds(10)) {
            channel.sent.filter { $0 == DeviceFrames.encode(DeviceEventRequest.sessionUndo(machine: name)) }.count == 2
        }
        channel.deliver(DeviceFrames.encode(DeviceEvent.sessionUndo(machine: name, undo: newer, failure: nil)))
        try await eventually(timeout: .seconds(10)) {
            channel.sent.contains(
                DeviceFrames.encode(DeviceEventRequest.undoAgentSession(machine: name, expecting: newer.snapshot)))
        }
        channel.deliver(DeviceFrames.encode(DeviceEvent.undone(machine: name, snapshot: newer.snapshot, failure: nil)))
        try await undoing.value
        #expect(asked.withLock { $0 } == [first, newer])

        let sentBefore = channel.sent.count
        try await model.undoAgentSession(of: machine, on: Self.studio.id, from: newer) { _ in false }
        #expect(channel.sent.count == sentBefore, "Cancel sends nothing")

        let shuttingDown = Task { try await model.power(.shutDown, of: machine, on: Self.studio.id) }
        try await eventually(timeout: .seconds(10)) {
            channel.sent.contains(DeviceFrames.encode(DeviceEventRequest.power(machine: name, action: .shutDown)))
        }
        channel.deliver(DeviceFrames.encode(DeviceEvent.powered(machine: name, action: .start, failure: nil)))
        channel.deliver(
            DeviceFrames.encode(DeviceEvent.powered(machine: name, action: .shutDown, failure: "It isn't running.")))
        await #expect(throws: ServiceError.remoteUnavailable("It isn't running.")) { try await shuttingDown.value }
    }

    @Test func aPairedMacsQuestionIsAnsweredThroughItsHelper() async throws {
        let announced = Locked<[String]>([])
        let (model, _) = model(
            alerts: RemoteMacsModel.Alerts(announce: { _, name, _ in announced.withLock { $0.append(name) } }))
        await model.reload()
        let question = ApprovalModelTests.question(3)
        channel.deliver(DeviceFrames.encode(DeviceEvent.questions([question])))
        try await eventually(timeout: .seconds(10)) { model.current?.question.id == question.id }
        #expect(model.current?.mac.name == "Studio" && announced.withLock { $0 } == ["Studio"])

        let approvals = try #require(model.approvals[Self.studio.id])
        let answering = Task { try await approvals.answer(question.id, with: .deny) }
        try await eventually(timeout: .seconds(10)) {
            channel.sent == [DeviceFrames.encode(DeviceEventRequest.answer(question.id, .deny))]
        }
        channel.deliver(DeviceFrames.encode(DeviceEvent.answered(question.id, failure: nil)))
        try await answering.value
        #expect(model.current == nil)
    }

    @Test func aNotificationsLinkBringsThatMacsQuestionForward() async throws {
        let laptop = RemoteMac(
            name: "Laptop", fingerprint: DeviceFingerprint(spki: Data("laptop".utf8)), address: "laptop.local",
            pairedAt: .now)
        let channels = [Self.studio.id.rawValue: FakeLineChannel(), laptop.id.rawValue: FakeLineChannel()]
        let announced = Locked<[RemoteApprovalLink]>([])
        let model = RemoteMacsModel(
            devices: FakeRemoteDeviceService(
                devices: RemoteDevices(thisMac: nil, paired: [], reached: [Self.studio, laptop])),
            connect: { request in try #require(channels[request.mac]) },
            alerts: RemoteMacsModel.Alerts(announce: { mac, _, question in
                announced.withLock { $0.append(RemoteApprovalLink(mac: mac, question: question.id)) }
            }),
            timing: RemoteMacsModel.Timing(devices: .milliseconds(20), retry: .milliseconds(20)))
        await model.reload()
        let first = ApprovalModelTests.question(1)
        let asked = ApprovalModelTests.question(2)
        try #require(channels[Self.studio.id.rawValue]).deliver(DeviceFrames.encode(DeviceEvent.questions([first])))
        try await eventually(timeout: .seconds(10)) { model.current?.question.id == first.id }
        try #require(channels[laptop.id.rawValue]).deliver(DeviceFrames.encode(DeviceEvent.questions([asked])))
        let link = RemoteApprovalLink(mac: laptop.id, question: asked.id)
        try await eventually(timeout: .seconds(10)) { announced.withLock { $0 }.contains(link) }
        #expect(model.current?.mac.name == "Studio")

        #expect(RemoteApprovalLink(url: link.url) == link)
        #expect(!model.open(RemoteApprovalLink(mac: Self.studio.id, question: asked.id).url))
        #expect(!model.open(asked.id.url))
        #expect(model.open(link.url))
        #expect(model.current?.mac.name == "Laptop" && model.current?.question.id == asked.id)

        let denying = Task { try await model.deny(link) }
        let laptopChannel = try #require(channels[laptop.id.rawValue])
        try await eventually(timeout: .seconds(10)) {
            laptopChannel.sent == [DeviceFrames.encode(DeviceEventRequest.answer(asked.id, .deny))]
        }
        laptopChannel.deliver(DeviceFrames.encode(DeviceEvent.answered(asked.id, failure: nil)))
        try await denying.value
        #expect(model.current?.question.id == first.id)
        #expect(try #require(channels[Self.studio.id.rawValue]).sent.isEmpty)
    }

    @Test func aQuestionTheOtherMacForgotLeavesWhenItsEventsConnectAgain() async throws {
        let connections = [FakeLineChannel(), FakeLineChannel()]
        let dialed = Locked(0)
        let announced = Locked<[ApprovalID]>([])
        let withdrawn = Locked<[ApprovalID]>([])
        let model = RemoteMacsModel(
            devices: FakeRemoteDeviceService(devices: RemoteDevices(thisMac: nil, paired: [], reached: [Self.studio])),
            connect: { _ in
                let index = dialed.withLock { count in
                    defer { count += 1 }
                    return count
                }
                return connections[min(index, connections.count - 1)]
            },
            alerts: RemoteMacsModel.Alerts(
                announce: { _, _, question in announced.withLock { $0.append(question.id) } },
                withdraw: { id in withdrawn.withLock { $0.append(id) } }),
            timing: RemoteMacsModel.Timing(devices: .milliseconds(20), retry: .milliseconds(20)))
        await model.reload()
        let forgotten = ApprovalModelTests.question(1)
        let kept = ApprovalModelTests.question(2)
        connections[0].deliver(DeviceFrames.encode(DeviceEvent.opened(host: "Studio")))
        connections[0].deliver(DeviceFrames.encode(DeviceEvent.questions([forgotten, kept])))
        connections[0].deliver(DeviceFrames.encode(DeviceEvent.caughtUp))
        let approvals = try #require(model.approvals[Self.studio.id])
        try await eventually(timeout: .seconds(10)) { approvals.questions.map(\.id) == [forgotten.id, kept.id] }
        #expect(model.current?.question.id == forgotten.id)

        connections[0].end()
        try await eventually(timeout: .seconds(10)) { dialed.withLock { $0 } == 2 }
        let asked = ApprovalModelTests.question(4)
        connections[1].deliver(DeviceFrames.encode(DeviceEvent.opened(host: "Studio")))
        connections[1].deliver(DeviceFrames.encode(DeviceEvent.questions([kept])))
        try await Task.sleep(for: .milliseconds(300))
        #expect(
            approvals.questions.map(\.id) == [forgotten.id, kept.id], "it may still come before the host caught up")
        connections[1].deliver(DeviceFrames.encode(DeviceEvent.caughtUp))
        connections[1].deliver(DeviceFrames.encode(DeviceEvent.questions([asked])))
        try await eventually(timeout: .seconds(10)) { approvals.questions.map(\.id) == [kept.id, asked.id] }
        #expect(model.current?.question.id == kept.id)
        #expect(withdrawn.withLock { $0 } == [forgotten.id])
        #expect(announced.withLock { $0 } == [forgotten.id, kept.id, asked.id])
    }

    // Unpaired: its questions' notifications go with it.
    @Test func aMacThatIsNoLongerPairedTakesItsNotificationsAlong() async throws {
        let devices = FakeRemoteDeviceService(devices: RemoteDevices(thisMac: nil, paired: [], reached: [Self.studio]))
        let withdrawn = Locked<[ApprovalID]>([])
        let channel = channel
        let model = RemoteMacsModel(
            devices: devices, connect: { _ in channel },
            alerts: RemoteMacsModel.Alerts(withdraw: { id in withdrawn.withLock { $0.append(id) } }),
            timing: RemoteMacsModel.Timing(devices: .milliseconds(20), retry: .milliseconds(20)))
        await model.reload()
        let question = ApprovalModelTests.question(1)
        channel.deliver(DeviceFrames.encode(DeviceEvent.questions([question])))
        try await eventually(timeout: .seconds(10)) { model.current?.question.id == question.id }

        _ = try await devices.unpairDevice("Studio")
        await model.reload()
        #expect(model.current == nil && model.approvals.isEmpty)
        #expect(withdrawn.withLock { $0 } == [question.id])
    }
}
