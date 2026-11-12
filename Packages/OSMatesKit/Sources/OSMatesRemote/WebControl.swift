import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// osmatesd decides and records each of the page's commands as the session's passkey, as a paired Mac's (ADR-0174).
extension WebEndpoint {
    static let controlPaths: Set<String> = [
        "/v1/web/control", "/v1/web/sign-in", "/v1/web/session-undo", "/v1/web/undo", "/v1/web/power",
    ]

    struct ControlBody: Decodable {
        var machine: String
        var change: PersonControl
    }

    struct SignInBody: Decodable {
        var machine: String
        var assumingLocked: Bool?
    }

    struct MachineBody: Decodable {
        var machine: String
    }

    struct UndoBody: Decodable {
        var machine: String
        var snapshot: UUID
    }

    struct PowerBody: Decodable {
        var machine: String
        var action: RemoteMachinePower
    }

    // The page's request as a paired Mac's `/v1/events` carries it, within the same bounds; nil for anything else.
    static func controlRequest(_ path: String, _ body: Data) -> DeviceEventRequest? {
        let request: DeviceEventRequest? =
            switch path {
            case "/v1/web/control":
                decode(ControlBody.self, body).map { .control(machine: $0.machine, change: $0.change) }
            case "/v1/web/sign-in":
                decode(SignInBody.self, body).map {
                    .signIn(machine: $0.machine, assumingLocked: $0.assumingLocked ?? false)
                }
            case "/v1/web/session-undo": decode(MachineBody.self, body).map { .sessionUndo(machine: $0.machine) }
            case "/v1/web/undo":
                decode(UndoBody.self, body).map { .undoAgentSession(machine: $0.machine, expecting: $0.snapshot) }
            case "/v1/web/power": decode(PowerBody.self, body).map { .power(machine: $0.machine, action: $0.action) }
            default: nil
            }
        return request?.isWithinBounds == true ? request : nil
    }

    func requestsUnderWay(of passkey: RemoteDeviceID) -> EventRequestsUnderWay {
        underWay.withLock { underWay in
            if let existing = underWay[passkey] { return existing }
            let made = EventRequestsUnderWay()
            underWay[passkey] = made
            return made
        }
    }

    func perform(_ path: String, _ body: Data, as passkey: RemoteDeviceID) async -> HTTPAnswer {
        guard let request = Self.controlRequest(path, body), let work = EventRequestsUnderWay.Work(request) else {
            return Self.error(400, "That isn't a request this Mac takes.")
        }
        let underWay = requestsUnderWay(of: passkey)
        switch underWay.admit(work) {
        case .runs: break
        case .answeredWithTheOneUnderWay: return Self.error(409, "This Mac is still doing that.")
        case .refused(let reason): return Self.error(409, "This Mac didn't take it: \(reason).")
        }
        defer { underWay.end(work) }
        do {
            switch request {
            case .signIn(let machine, let assumingLocked):
                let verification = try await requests.signIn(machine, assumingLocked: assumingLocked, as: passkey)
                return Self.json(["status": verification.status.rawValue])
            case .control(let machine, let change):
                try await requests.control(change, of: machine, as: passkey)
                return Self.json(["controlled": change.rawValue])
            case .sessionUndo(let machine):
                return Self.json(WebSessionUndo(try await requests.sessionUndo(of: machine, as: passkey)))
            case .undoAgentSession(let machine, let snapshot):
                try await requests.undoAgentSession(of: machine, expecting: snapshot, as: passkey)
                return Self.json(["undone": true])
            case .power(let machine, let action):
                try await requests.power(action, of: machine, as: passkey)
                return Self.json(["powered": action.rawValue])
            case .answer:
                return Self.error(400, "That isn't a request this Mac takes.")
            }
        } catch {
            return Self.refused(error)
        }
    }

    // Past `answerWait` the answer streams as 200, a refusal in its body; the request goes on if the browser goes.
    func streamed(_ head: HTTPHead, body: Data) -> HTTPReply {
        let stream = AnswerStream()
        let wait = answerWait
        let timer = Task {
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            stream.begin()
        }
        Task {
            let answer = await self.answer(head, body: body)
            timer.cancel()
            stream.end(with: answer)
        }
        return .stream(stream.reply)
    }
}

// Each part is yielded under the lock, so the body never comes before its head.
final class AnswerStream: Sendable {
    private enum Phase {
        case waiting, begun, answered
    }

    let reply = HTTPReplyStream(heartbeat: Data(" ".utf8))
    private let phase = Mutex(Phase.waiting)

    func begin() {
        phase.withLock { phase in
            guard phase == .waiting else { return }
            phase = .begun
            reply.yield(.begin(WebPages.headers(type: "application/json")))
        }
    }

    func end(with answer: HTTPAnswer) {
        phase.withLock { phase in
            reply.yield(phase == .begun ? .body(answer.body) : .answer(answer))
            phase = .answered
        }
        reply.finish()
    }
}

// What Undo Agent Session returns the machine to, for the page's question; nil without a session's snapshot.
struct WebSessionUndo: Encodable {
    struct Undo: Encodable {
        var snapshot: UUID
        var createdAt: Date
        var agent: String?
        // What the revert saves first, in the machine window's words (ADR-0079).
        var savedFirst: String?
    }

    var undo: Undo?

    private enum CodingKeys: String, CodingKey {
        case undo
    }

    init(_ undo: RemoteSessionUndo?) {
        self.undo = undo.map {
            Undo(
                snapshot: $0.snapshot, createdAt: $0.createdAt, agent: $0.agent.map(GuestText.printable),
                savedFirst: $0.savedFirst.map(Self.savedFirst))
        }
    }

    // Null, not left out, so the page tells no snapshot from an answer cut short.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(undo, forKey: .undo)
    }

    static func savedFirst(_ saved: SavedBeforeRevert) -> String {
        switch saved {
        case .disk(runningWorkIsLost: true): "OSMates saves the disk first. Unsaved work in open apps is lost."
        case .disk(runningWorkIsLost: false): "OSMates saves the disk first."
        case .wholeMachine: "OSMates saves the machine as it is first."
        case .nothing(.volumeFull): "OSMates can’t save the current state first, because the disk is full."
        case .nothing(.volumeLow): "OSMates can’t save the current state first, because the disk is nearly full."
        case .nothing(let reason): "OSMates can’t save the current state first, because \(reason.cause)."
        case .notAsked: "Nothing is saved first."
        }
    }
}
