import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import os

// A read is never cancelled: a cancelled wait would end the stream for good.
final class StreamReader: @unchecked Sendable {
    // Read by one task at a time, which every route's sequence of steps keeps to.
    private var iterator: AsyncStream<Data>.AsyncIterator

    init(_ stream: AsyncStream<Data>) {
        iterator = stream.makeAsyncIterator()
    }

    convenience init(_ channel: any DeviceChannel) {
        self.init(channel.frames)
    }

    // Nil once the connection ended.
    func next() async -> Data? {
        await iterator.next()
    }

    // The read left waiting ends with the connection, which the caller then closes.
    func next(within limit: Duration) async -> Data? {
        let reading = Task { await self.next() }
        let waiting = Task { try? await Task.sleep(for: limit) }
        let raced = await withTaskCancellationHandler {
            await race(reading, waiting)
        } onCancel: {
            waiting.cancel()
        }
        switch raced {
        case .first(let frame):
            waiting.cancel()
            return frame
        case .second:
            return nil
        }
    }
}

enum Raced<First: Sendable, Second: Sendable>: Sendable {
    case first(First)
    case second(Second)
}

// Whichever task ends first; neither is cancelled, so the one that loses still gives its value later.
func race<First: Sendable, Second: Sendable>(_ first: Task<First, Never>, _ second: Task<Second, Never>) async
    -> Raced<First, Second>
{
    await withCheckedContinuation { continuation in
        let done = RaceDone()
        Task {
            let value = await first.value
            if done.claim() { continuation.resume(returning: .first(value)) }
        }
        Task {
            let value = await second.value
            if done.claim() { continuation.resume(returning: .second(value)) }
        }
    }
}

private final class RaceDone: Sendable {
    private let claimed = Mutex(false)

    func claim() -> Bool {
        claimed.withLock { claimed in
            defer { claimed = true }
            return !claimed
        }
    }
}

// Who connected, as TLS proved it, and from where.
public struct DevicePeerIdentity: Sendable {
    public var spki: Data
    public var address: String

    public init(spki: Data, address: String) {
        self.spki = spki
        self.address = address
    }

    public var fingerprint: DeviceFingerprint { DeviceFingerprint(spki: spki) }
}

// The host's side of the device protocol, without sockets: pairing, events and MCP (ADR-0151 points 4, 6 and 7).
public struct DeviceHost: Sendable {
    public var name: String
    public var spki: Data
    public var service: any RemoteDeviceHelperService
    public var requests: any RemoteDeviceRequests
    public var sessions: any DeviceSessionEndpoint
    public var trust: DeviceTrust
    // How often the machines are read again for a paired Mac's events.
    public var machinesEvery: Duration
    public var questionsWait: Duration
    // What the person has to type the code and confirm it on the other Mac.
    public var confirmation: Duration
    // A route's first messages, and a pairing's reveal, come within this.
    public var messageWait: Duration
    // The device protocol this host speaks.
    public var version: Int
    // The host's own reads for its events are not the person's acts (ADR-0150 point 10).
    public var activity: @Sendable () -> Void
    // A machine's view: the worker's socket osmatesd hands over, read and written as view messages (ADR-0174).
    public var views: (any RemoteViewOpener)?
    public var viewChannel: (@Sendable (FileHandle) -> any ViewChannel)?

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote")

    public init(
        name: String, spki: Data, service: any RemoteDeviceHelperService, requests: any RemoteDeviceRequests,
        sessions: any DeviceSessionEndpoint, trust: DeviceTrust, machinesEvery: Duration = .seconds(2),
        questionsWait: Duration = .seconds(30), confirmation: Duration = .seconds(5 * 60),
        messageWait: Duration = .seconds(10), version: Int = DeviceProtocol.version,
        activity: @escaping @Sendable () -> Void = {}, views: (any RemoteViewOpener)? = nil,
        viewChannel: (@Sendable (FileHandle) -> any ViewChannel)? = nil
    ) {
        self.name = name
        self.spki = spki
        self.service = service
        self.requests = requests
        self.sessions = sessions
        self.trust = trust
        self.machinesEvery = machinesEvery
        self.questionsWait = questionsWait
        self.confirmation = confirmation
        self.messageWait = messageWait
        self.version = version
        self.activity = activity
        self.views = views
        self.viewChannel = viewChannel
    }

    // A refusal on the route's own message, then the close.
    static func refusal(_ error: any Error) -> DeviceRefusal {
        guard let error = error as? ServiceError else {
            return DeviceRefusal(
                code: ServiceError.EncodedCase.remoteUnavailable.rawValue, message: String(describing: error))
        }
        let message: String =
            switch error {
            case .deviceNotAllowed(let reason), .remoteUnavailable(let reason): reason
            case .deviceProtocolMismatch(let update): update
            case .remoteViewUnavailable(let machine, _): machine
            default: error.description
            }
        var refusal = DeviceRefusal(code: error.encodedCase.rawValue, message: message)
        if case .remoteViewUnavailable(_, let reason) = error {
            refusal.viewReason = reason
        }
        return refusal
    }

    func versionRefusal() -> DeviceRefusal {
        DeviceRefusal(
            code: ServiceError.EncodedCase.deviceProtocolMismatch.rawValue,
            message: "this Mac speaks version \(version) of the device protocol", version: version)
    }

    static let notPaired = DeviceRefusal(
        code: ServiceError.EncodedCase.deviceNotAllowed.rawValue, message: "this Mac isn't paired with it")

    // One connection, once its WebSocket is up: the route, the version it asked for and who it is.
    public func serve(
        _ route: DeviceProtocol.Route, version: Int?, channel: any DeviceChannel, peer: DevicePeerIdentity,
        target: String? = nil
    )
        async
    {
        let reader = StreamReader(channel)
        guard version == self.version else {
            await refuse(route, versionRefusal(), on: channel)
            return
        }
        switch route {
        case .pair:
            guard trust.isPairing() else {
                let closed = DeviceRefusal(
                    code: ServiceError.EncodedCase.deviceNotAllowed.rawValue,
                    message: "no pairing window is open on this Mac: choose Pair a Mac... there first")
                await refuse(route, closed, on: channel)
                return
            }
            await pair(channel, reader: reader, peer: peer)
        case .events, .mcp:
            guard let device = trust.device(of: peer.fingerprint) else {
                await refuse(route, Self.notPaired, on: channel)
                return
            }
            guard
                (try? await service.deviceConnection(device, route: route, address: peer.address, opened: true)) != nil
            else {
                await refuse(route, Self.notPaired, on: channel)
                return
            }
            if route == .events {
                await events(channel, reader: reader, device: device, fingerprint: peer.fingerprint)
            } else {
                await mcp(channel, reader: reader, device: device, address: peer.address)
            }
            _ = try? await service.deviceConnection(device, route: route, address: peer.address, opened: false)
        case .view:
            guard let device = trust.device(of: peer.fingerprint) else {
                await refuse(route, Self.notPaired, on: channel)
                return
            }
            guard let machine = DeviceProtocol.viewMachine(of: target ?? route.rawValue) else {
                await refuse(route, Self.malformed, on: channel)
                return
            }
            guard
                (try? await service.deviceConnection(device, route: route, address: peer.address, opened: true)) != nil
            else {
                await refuse(route, Self.notPaired, on: channel)
                return
            }
            await view(machine, channel, reader: reader, device: device)
            _ = try? await service.deviceConnection(device, route: route, address: peer.address, opened: false)
        }
    }

    private func refuse(_ route: DeviceProtocol.Route, _ refusal: DeviceRefusal, on channel: any DeviceChannel) async {
        let frame: Data =
            switch route {
            case .pair: DeviceFrames.encode(PairingMessage.refused(refusal))
            case .events: DeviceFrames.encode(DeviceEvent.refused(refusal))
            case .mcp: DeviceFrames.encode(DeviceMCPControl.refused(refusal))
            case .view: DeviceFrames.encode(DeviceViewControl.refused(refusal))
            }
        await channel.send(frame)
        await channel.close(refusal)
    }

    // MARK: - /v1/pair

    // The client commits, the host answers its nonce, the client reveals; the person types the code here.
    private func pair(_ channel: any DeviceChannel, reader: StreamReader, peer: DevicePeerIdentity) async {
        guard let first = await reader.next(within: messageWait),
            case .hello(let peerName, let commitment)? = try? DeviceFrames.pairing(first)
        else { return await channel.close(Self.malformed) }
        activity()
        let hostNonce = PairingNonce.make()
        await channel.send(DeviceFrames.encode(PairingMessage.nonce(hostNonce, host: name)))
        guard let second = await reader.next(within: messageWait),
            case .reveal(let clientNonce)? = try? DeviceFrames.pairing(second), commitment.opens(with: clientNonce)
        else { return await channel.close(Self.malformed) }
        activity()
        let ask = PairingAsk(
            name: peerName, fingerprint: peer.fingerprint,
            code: PairingCode.make(
                hostSPKI: spki, clientSPKI: peer.spki, clientNonce: clientNonce, hostNonce: hostNonce))
        let service = service
        // A Mac that leaves before the code is typed gives the window back to the next.
        let reading = Task { await reader.next() }
        let asking = Task { (try? await service.askPairing(ask)) ?? .refused(.closed) }
        let answer: PairingAnswer
        switch await race(asking, reading) {
        case .first(let answered):
            answer = answered
        case .second:
            try? await service.pairingAskEnded(ask.fingerprint)
            answer = await asking.value
        }
        switch answer {
        case .paired(let mac):
            await channel.send(DeviceFrames.encode(PairingMessage.paired(as: mac.name)))
            let waiting = Task { [confirmation] in try? await Task.sleep(for: confirmation) }
            var kept: Bool?
            if case .first(let frame?) = await race(reading, waiting),
                case .kept(let answer)? = try? DeviceFrames.pairing(frame)
            {
                activity()
                kept = answer
            }
            waiting.cancel()
            // Only the other Mac's person saying no takes the key off: the person here typed its code.
            if kept == false {
                try? await service.forgetPairedMac(mac.fingerprint)
            }
            await channel.close(nil)
        case .refused(let end):
            let refusal = DeviceRefusal(code: ServiceError.EncodedCase.deviceNotAllowed.rawValue, message: end.reason)
            await channel.send(DeviceFrames.encode(PairingMessage.refused(refusal)))
            await channel.close(refusal)
        }
    }

    static let malformed = DeviceRefusal(
        code: ServiceError.EncodedCase.deviceNotAllowed.rawValue,
        message: "the other Mac sent what the device protocol doesn't take")

    // MARK: - /v1/events

    // The machines when they change, the person's questions, and the answers the Mac sends back.
    private func events(
        _ channel: any DeviceChannel, reader: StreamReader, device: RemoteDeviceID, fingerprint: DeviceFingerprint
    ) async {
        await channel.send(DeviceFrames.encode(DeviceEvent.opened(host: name)))
        let (requests, trust, every, wait, activity) = (requests, trust, machinesEvery, questionsWait, activity)
        // Then `caughtUp`, so the Mac drops an open question this Mac forgot, as after a restart here.
        guard let known = try? await requests.questions(as: device, after: nil, waiting: .zero) else {
            return await channel.close(trust.device(of: fingerprint) == device ? nil : Self.notPaired)
        }
        let knownUpTo = await Self.send(known, on: channel)
        await channel.send(DeviceFrames.encode(DeviceEvent.caughtUp))
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                var last: [RemoteMachine]?
                while !Task.isCancelled, trust.device(of: fingerprint) == device {
                    guard let machines = try? await requests.machines(as: device) else { return }
                    if machines != last {
                        last = machines
                        await channel.send(
                            DeviceFrames.encode(
                                DeviceEvent.machines(Array(machines.prefix(DeviceProtocol.maximumMachines)))))
                    }
                    try? await Task.sleep(for: every)
                }
            }
            group.addTask {
                // What changed since, as the app's own sheet takes it; the next read after the last one sent.
                var sequence = knownUpTo
                while !Task.isCancelled {
                    guard let changed = try? await requests.questions(as: device, after: sequence, waiting: wait)
                    else { return }
                    sequence = await Self.send(changed, on: channel) ?? sequence
                }
            }
            group.addTask {
                // A Sign In, a stop or an undo takes minutes, so each runs beside the reading.
                let underWay = EventRequestsUnderWay()
                await withDiscardingTaskGroup { running in
                    while let frame = await reader.next() {
                        guard let request = try? DeviceFrames.eventRequest(frame) else {
                            await channel.close(Self.malformed)
                            break
                        }
                        activity()
                        guard let work = EventRequestsUnderWay.Work(request) else {
                            await channel.send(
                                DeviceFrames.encode(await Self.answer(request, by: requests, as: device)))
                            continue
                        }
                        switch underWay.admit(work) {
                        case .runs:
                            running.addTask {
                                let event = await Self.answer(request, by: requests, as: device)
                                underWay.end(work)
                                await channel.send(DeviceFrames.encode(event))
                            }
                        case .answeredWithTheOneUnderWay:
                            break
                        case .refused(let message):
                            await channel.send(DeviceFrames.encode(Self.failed(request, message)))
                        }
                    }
                    running.cancelAll()
                }
            }
            // The Mac went, or this one stopped serving it: everything of the connection ends.
            await group.next()
            group.cancelAll()
        }
        await channel.close(trust.device(of: fingerprint) == device ? nil : Self.notPaired)
    }

    private static func answer(
        _ request: DeviceEventRequest, by requests: any RemoteDeviceRequests, as device: RemoteDeviceID
    ) async -> DeviceEvent {
        do {
            switch request {
            case .signIn(let machine, let assumingLocked):
                let verification = try await requests.signIn(machine, assumingLocked: assumingLocked, as: device)
                return .signedIn(machine: machine, status: verification.status, failure: nil)
            case .control(let machine, let change):
                try await requests.control(change, of: machine, as: device)
                return .controlled(machine: machine, change: change, failure: nil)
            case .sessionUndo(let machine):
                return .sessionUndo(
                    machine: machine, undo: try await requests.sessionUndo(of: machine, as: device), failure: nil)
            case .undoAgentSession(let machine, let snapshot):
                try await requests.undoAgentSession(of: machine, expecting: snapshot, as: device)
                return .undone(machine: machine, snapshot: snapshot, failure: nil)
            case .power(let machine, let action):
                try await requests.power(action, of: machine, as: device)
                return .powered(machine: machine, action: action, failure: nil)
            case .answer(let id, let answer):
                try await requests.answer(id, with: answer, as: device)
                return .answered(id, failure: nil)
            }
        } catch {
            if case .undoAgentSession(let machine, let snapshot) = request {
                return .undone(machine: machine, snapshot: snapshot, failure: refusal(error))
            }
            return failed(request, refusal(error).message)
        }
    }

    private static func failed(_ request: DeviceEventRequest, _ message: String) -> DeviceEvent {
        switch request {
        case .signIn(let machine, _): .signedIn(machine: machine, status: nil, failure: message)
        case .control(let machine, let change): .controlled(machine: machine, change: change, failure: message)
        case .sessionUndo(let machine): .sessionUndo(machine: machine, undo: nil, failure: message)
        case .undoAgentSession(let machine, let snapshot):
            .undone(
                machine: machine, snapshot: snapshot,
                failure: DeviceRefusal(code: ServiceError.EncodedCase.remoteUnavailable.rawValue, message: message))
        case .power(let machine, let action): .powered(machine: machine, action: action, failure: message)
        case .answer(let id, _): .answered(id, failure: message)
        }
    }

    // Every change, oldest first, in events of at most maximumQuestions; the last sequence sent.
    private static func send(_ changed: [ApprovalRequest], on channel: any DeviceChannel) async -> UInt64? {
        let ordered = changed.sorted { $0.sequence < $1.sequence }
        var sent: UInt64?
        for start in stride(from: 0, to: ordered.count, by: DeviceProtocol.maximumQuestions) {
            guard !Task.isCancelled else { break }
            let batch = ordered[start..<min(start + DeviceProtocol.maximumQuestions, ordered.count)]
            await channel.send(DeviceFrames.encode(DeviceEvent.questions(Array(batch))))
            sent = batch.last?.sequence ?? sent
        }
        return sent
    }

    // MARK: - /v1/view

    // osmatesd checks the machine and counts the views; the refusal names why, as a view's code.
    private func view(_ machine: String, _ channel: any DeviceChannel, reader: StreamReader, device: RemoteDeviceID)
        async
    {
        guard let views, let viewChannel else {
            let refusal = DeviceRefusal(
                code: ServiceError.EncodedCase.remoteUnavailable.rawValue, message: "this Mac serves no views")
            await refuse(.view, refusal, on: channel)
            return
        }
        let socket: FileHandle
        do {
            socket = try await views.openView(of: machine, as: device)
        } catch {
            await refuse(.view, Self.refusal(error), on: channel)
            return
        }
        activity()
        let worker = viewChannel(socket)
        await channel.send(
            DeviceFrames.encode(DeviceViewControl.opened(host: name)),
            thenOnUnpairing: ViewMessage.ended(.notAllowed).encoded)
        await ViewRelay(activity: activity).host(channel, reader: reader, worker: worker)
    }

    // MARK: - /v1/mcp

    // An agent session on this Mac for a command on the other: its lines both ways, unread here past the check.
    private func mcp(_ channel: any DeviceChannel, reader: StreamReader, device: RemoteDeviceID, address: String) async
    {
        guard let first = await reader.next(within: messageWait),
            case .open(let hello)? = try? DeviceFrames.mcpControl(first), let checked = hello.checked
        else { return await channel.close(Self.malformed) }
        let attachment: DeviceAttachment
        do {
            attachment = try await sessions.open(checked, device: device, address: address)
        } catch {
            let refusal = Self.refusal(error)
            await channel.send(DeviceFrames.encode(DeviceMCPControl.refused(refusal)))
            await channel.close(refusal)
            return
        }
        await channel.send(DeviceFrames.encode(DeviceMCPControl.opened(session: attachment.session, host: name)))
        await sessions.attach(
            attachment, peer: DeviceSessionPeer(send: { await channel.send($0) }, end: { await channel.close($0) }))
        while let frame = await reader.next() {
            guard DeviceFrames.isMCPLine(frame) else {
                await channel.close(Self.malformed)
                break
            }
            await sessions.receive(frame, on: attachment)
        }
        if channel.endedNormally {
            await sessions.finish(attachment)
        } else {
            await sessions.cut(attachment)
        }
    }
}

// One at a time for a machine and kind, 16 in all: the Mac answers every wait of a machine and kind with one answer.
final class EventRequestsUnderWay: Sendable {
    enum Work: Hashable, Sendable {
        case signIn(String)
        case control(String, PersonControl)
        case sessionUndo(String)
        case undo(String, UUID)
        case power(String, RemoteMachinePower)

        init?(_ request: DeviceEventRequest) {
            switch request {
            case .signIn(let machine, _): self = .signIn(machine)
            case .control(let machine, let change): self = .control(machine, change)
            case .sessionUndo(let machine): self = .sessionUndo(machine)
            case .undoAgentSession(let machine, let snapshot): self = .undo(machine, snapshot)
            case .power(let machine, let action): self = .power(machine, action)
            case .answer: return nil
            }
        }

        fileprivate var slot: Slot {
            switch self {
            case .signIn(let machine): Slot(machine: machine, kind: .signIn)
            case .control(let machine, _): Slot(machine: machine, kind: .control)
            case .sessionUndo(let machine): Slot(machine: machine, kind: .sessionUndo)
            case .undo(let machine, _): Slot(machine: machine, kind: .undo)
            case .power(let machine, _): Slot(machine: machine, kind: .power)
            }
        }
    }

    enum Admission: Hashable, Sendable {
        case runs
        case answeredWithTheOneUnderWay
        case refused(String)
    }

    fileprivate struct Slot: Hashable {
        enum Kind: Hashable {
            case signIn, control, sessionUndo, undo, power
        }

        var machine: String
        var kind: Kind
    }

    static let most = 16

    private let underWay = Mutex<[Slot: Work]>([:])

    func admit(_ work: Work) -> Admission {
        underWay.withLock { underWay in
            if let running = underWay[work.slot] {
                return running == work
                    ? .answeredWithTheOneUnderWay
                    : .refused("another request of this kind for this machine is still under way")
            }
            guard underWay.count < Self.most else {
                return .refused("this Mac has \(Self.most) requests of the other Mac under way")
            }
            underWay[work.slot] = work
            return .runs
        }
    }

    func end(_ work: Work) {
        underWay.withLock { _ = $0.removeValue(forKey: work.slot) }
    }
}
