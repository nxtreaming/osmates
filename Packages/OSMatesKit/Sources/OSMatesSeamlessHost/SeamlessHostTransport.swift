import Foundation
import IOSurface
import OSMatesSeamlessWire
import XPC
import os

// A worker's message as the host gets it, with the surface that rides beside `surface(slot:width:height:)`.
public struct WorkerDelivery: Sendable {
    public var message: WorkerMessage
    public var surface: IOSurface?

    public init(_ message: WorkerMessage, surface: IOSurface? = nil) {
        self.message = message
        self.surface = surface
    }
}

// How a host reaches its worker: over XPC from a launcher, or directly inside the worker.
@MainActor
public protocol SeamlessHostTransport: AnyObject {
    // `receive` gets the worker's messages in order, and `ended` once when the session ends, but not after `cancel`.
    func start(
        receiving receive: @escaping @MainActor (WorkerDelivery) -> Void,
        ended: @escaping @MainActor (String?) -> Void) throws
    // Throws for a message out of the wire's bounds, which is dropped; a session that failed ends instead.
    func send(_ message: HostMessage) throws
    func cancel()
}

// A launcher's session with the worker, from the endpoint osmatesd handed it. A message out of bounds ends it.
@MainActor
public final class XPCSeamlessTransport: SeamlessHostTransport {
    private let endpoint: XPCEndpoint
    private let requirement: XPCPeerRequirement?
    private var session: XPCSession?
    private var ended: (@MainActor (String?) -> Void)?

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "apps-only")

    public init(endpoint: XPCEndpoint, requirement: XPCPeerRequirement? = nil) {
        self.endpoint = endpoint
        self.requirement = requirement
    }

    public func start(
        receiving receive: @escaping @MainActor (WorkerDelivery) -> Void,
        ended: @escaping @MainActor (String?) -> Void
    ) throws {
        self.ended = ended
        // On the main queue, so that messages reach the host in the order they came.
        let session = try XPCSession(
            endpoint: endpoint, targetQueue: .main, options: .inactive,
            incomingMessageHandler: { [weak self] (dictionary: XPCDictionary) -> XPCDictionary? in
                let decoded = Result { () throws(WireError) in try WorkerMessage.decoded(from: dictionary) }
                MainActor.assumeIsolated {
                    switch decoded {
                    case .success(let (message, surface)):
                        guard self?.session != nil else { return }
                        receive(WorkerDelivery(message, surface: surface))
                    case .failure(let error):
                        self?.finish("The worker sent a message out of bounds: \(error)")
                    }
                }
                return nil
            },
            cancellationHandler: { [weak self] error in
                let reason = error.debugDescription
                MainActor.assumeIsolated { self?.finish(reason) }
            })
        if let requirement {
            session.setPeerRequirement(requirement)
        }
        try session.activate()
        self.session = session
    }

    public func send(_ message: HostMessage) throws {
        let dictionary = try message.encoded()
        guard let session else { return }
        do {
            try session.send(message: dictionary)
        } catch {
            finish("The worker took no message: \(error)")
        }
    }

    public func cancel() {
        ended = nil
        session?.cancel(reason: "The host closed.")
        session = nil
    }

    private func finish(_ reason: String) {
        guard let ended else { return }
        Self.logger.notice("The window host's session ended: \(reason, privacy: .public)")
        self.ended = nil
        session?.cancel(reason: reason)
        session = nil
        ended(reason)
    }
}

// The worker's own host, in its process: what each side sends reaches the other on the main actor, in order, and a
// message sent while one is being handled waits for it.
@MainActor
public final class DirectSeamlessTransport: SeamlessHostTransport {
    private let toWorker: @MainActor (HostMessage) -> Void
    private var receive: (@MainActor (WorkerDelivery) -> Void)?
    private var ended: (@MainActor (String?) -> Void)?
    private var pending: [WorkerDelivery] = []
    private var draining = false
    private var isOver = false

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "apps-only")

    // `send` gets each message the host sends.
    public init(send: @escaping @MainActor (HostMessage) -> Void) {
        toWorker = send
    }

    public func start(
        receiving receive: @escaping @MainActor (WorkerDelivery) -> Void,
        ended: @escaping @MainActor (String?) -> Void
    ) {
        self.receive = receive
        self.ended = ended
        drain()
    }

    public func send(_ message: HostMessage) throws {
        try message.validate()
        guard !isOver else { return }
        toWorker(message)
    }

    public func cancel() {
        isOver = true
        receive = nil
        ended = nil
        pending = []
    }

    // The worker's side: a message for the host, held until the host starts.
    public func deliver(_ message: WorkerMessage, surface: IOSurface? = nil) {
        guard !isOver else { return }
        do {
            try message.validate(surface: surface)
        } catch {
            Self.logger.fault("The worker's own host was sent a message out of bounds: \(error, privacy: .public)")
            return
        }
        pending.append(WorkerDelivery(message, surface: surface))
        drain()
    }

    // The worker's side: the session ends without a word to the host, as when the worker leaves.
    public func end(reason: String?) {
        guard !isOver else { return }
        let ended = ended
        cancel()
        ended?(reason)
    }

    private func drain() {
        guard !draining else { return }
        draining = true
        defer { draining = false }
        while !pending.isEmpty, let receive {
            receive(pending.removeFirst())
        }
    }
}
