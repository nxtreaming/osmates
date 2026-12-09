import Foundation
import LightweightCodeRequirements
import OSMatesApplication
import OSMatesDomain
import OSMatesSeamlessWire
import Synchronization
import XPC

// osmatesd's launcher service, com.osmates.OSMates.Daemon.launcher. It takes any process, as a launcher is signed ad
// hoc with no team, and holds each message to the code directory hash of the launcher it names in launchers.json; any
// other message ends the session (ADR-0249 point 13).
public final class LauncherService: Sendable {
    // Starts the machine when it is off, shows its apps alone and answers the worker's endpoint for the app.
    public typealias Opener = @Sendable (VirtualMachineID, String, Bool) async throws -> SeamlessEndpoint

    private let listener: XPCListener

    // On the Mach service; without one, an anonymous listener, which tests reach through its endpoint.
    public init(
        service: String? = WireKeys.launcherService, launchers: Launchers, open: @escaping Opener,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) throws {
        let handler: @Sendable (XPCListener.IncomingSessionRequest) -> XPCListener.IncomingSessionRequest.Decision = {
            request in
            let session = LauncherSession()
            let (decision, accepted) = request.accept(
                incomingMessageHandler: { (message: XPCReceivedMessage) -> (any Encodable)? in
                    let received = ReceivedLauncherMessage(message: message)
                    Task {
                        await Self.answer(received, in: session, launchers: launchers, open: open, log: log)
                    }
                    return nil
                },
                cancellationHandler: { _ in session.end() })
            session.keep(accepted)
            return decision
        }
        if let service {
            listener = try XPCListener(service: service, incomingSessionHandler: handler)
        } else {
            listener = XPCListener(incomingSessionHandler: handler)
        }
    }

    var endpoint: XPCEndpoint {
        listener.endpoint
    }

    public func cancel() {
        listener.cancel()
    }

    // The worker's endpoint once the machine runs its apps alone; another build's launcher is written again and told
    // to open itself anew.
    static func answer(
        _ received: ReceivedLauncherMessage, in session: LauncherSession, launchers: Launchers,
        open: Opener, log: @Sendable (String) -> Void
    ) async {
        let message = received.message
        let request: LauncherRequest
        do {
            let envelope = try message.decode(as: LauncherMessage.self)
            request = try JSONDecoder().decode(LauncherRequest.self, from: Data(envelope.m.utf8))
        } catch {
            log("A launcher's session ended: its message is not a launcher's request (\(error)).")
            return session.refuse("a message that is not a launcher's request")
        }
        guard case .connect(let machine, let app, let build, let opened) = request,
            let id = VirtualMachineID(machine), let record = await launchers.record(machine: machine, app: app),
            let hash = Data(hex: record.codeDirectoryHash, count: 20),
            let requirement = try? ProcessCodeRequirement.allOf(requirement: { CodeDirectoryHash(hash) }),
            message.senderSatisfies(.codeRequirement(requirement))
        else {
            log("A launcher's session ended: its process is not the launcher osmatesd wrote for what it names.")
            return session.refuse("a process that is not the launcher it names")
        }
        let answer: LauncherAnswer
        var endpoint: XPCEndpoint?
        if record.build != launchers.build || build != launchers.build {
            answer =
                await launchers.rewrite(machine: id)
                ? .rewritten : .refused(reason: "OSMates could not write this app again for its version.")
        } else {
            do {
                endpoint = try await open(id, app, opened).value as? XPCEndpoint
                answer = endpoint == nil ? .refused(reason: "The machine's worker gave no endpoint.") : .endpoint
            } catch {
                log("A launcher of machine \(machine) was refused: \(error)")
                answer = .refused(reason: ServiceError.text(of: error).description)
            }
        }
        guard let json = try? JSONEncoder().encode(answer) else { return session.refuse("an answer it cannot write") }
        message.reply(LauncherReply(m: String(decoding: json, as: UTF8.self), e: endpoint))
    }
}

// What a launcher sends and gets back, the message's JSON under `m` and the worker's endpoint under `e` (WireKeys),
// through XPC's coder: only a message the coder made decodes on a session that checks each sender, so a launcher sends
// and reads these with XPCSession's Codable calls, not as dictionaries.
struct LauncherMessage: Codable, Sendable {
    var m: String
}

struct LauncherReply: Codable, Sendable {
    var m: String
    var e: XPCEndpoint?
}

// Sendable as the received message is only read and replied to, which XPC allows from any thread.
struct ReceivedLauncherMessage: @unchecked Sendable {
    let message: XPCReceivedMessage
}

// A message refused before the listener handed over its session ends the session once it does.
final class LauncherSession: Sendable {
    private let state = Mutex<(session: XPCSession?, refused: String?)>((nil, nil))

    func keep(_ accepted: XPCSession) {
        let refused = state.withLock { state in
            state.session = state.refused == nil ? accepted : nil
            return state.refused
        }
        if let refused {
            accepted.cancel(reason: refused)
        }
    }

    func end() {
        state.withLock { $0.session = nil }
    }

    func refuse(_ reason: String) {
        let text = "osmatesd takes \(reason) from no one"
        let session = state.withLock { state in
            defer { state = (nil, text) }
            return state.session
        }
        session?.cancel(reason: text)
    }
}
