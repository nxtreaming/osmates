import Foundation
import OSMatesDomain
import Synchronization

// An HTTP header field as it came, or as an answer sends it.
public struct HTTPField: Hashable, Sendable {
    public var name: String
    public var value: String

    public init(_ name: String, _ value: String) {
        self.name = name
        self.value = value
    }
}

// What a listener read of a request before its body.
public struct HTTPHead: Hashable, Sendable {
    public var method: String
    public var target: String
    public var fields: [HTTPField]

    public init(method: String, target: String, fields: [HTTPField]) {
        self.method = method
        self.target = target
        self.fields = fields
    }

    public var path: String {
        String(target.prefix { $0 != "?" && $0 != "#" })
    }

    // Field names compare without case (RFC 9110 5.1).
    public func values(_ name: String) -> [String] {
        fields.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }

    public func value(_ name: String) -> String? {
        values(name).first
    }
}

// A whole answer: a status, its fields and its body. A refusal travels as the answer it gets.
public struct HTTPAnswer: Error, Hashable, Sendable {
    public var status: Int
    public var fields: [HTTPField]
    public var body: Data

    public init(status: Int, fields: [HTTPField] = [], body: Data = Data()) {
        self.status = status
        self.fields = fields
        self.body = body
    }

    public static let accepted = HTTPAnswer(status: 202)
}

// The listener writes a heartbeat while a stream is quiet, and 503 when the parts end before anything was written.
public final class HTTPReplyStream: Sendable {
    public enum Part: Hashable, Sendable {
        // The whole answer; nothing follows it.
        case answer(HTTPAnswer)
        // A stream begins with status 200 and these fields.
        case begin([HTTPField])
        case body(Data)
    }

    public let parts: AsyncStream<Part>
    public let heartbeat: Data
    private let continuation: AsyncStream<Part>.Continuation
    private let closed: Mutex<(@Sendable () -> Void)?>

    public init(heartbeat: Data, whenClientCloses: @escaping @Sendable () -> Void = {}) {
        self.heartbeat = heartbeat
        (parts, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
        closed = Mutex(whenClientCloses)
    }

    public func yield(_ part: Part) {
        continuation.yield(part)
    }

    public func finish() {
        closed.withLock { $0 = nil }
        continuation.finish()
    }

    // The client went before the answer ended.
    public func clientClosed() {
        let handler = closed.withLock { closed in
            defer { closed = nil }
            return closed
        }
        continuation.finish()
        handler?()
    }
}

public enum HTTPReply: Sendable {
    case answer(HTTPAnswer)
    case stream(HTTPReplyStream)
}

// What holds the helper's agent sessions: the HTTP endpoint's and the paired Macs' (ADR-0150 point 9, ADR-0151).
public protocol RemoteSessionHolder: Sendable {
    // osmatesd's sessions as of its state's sequence: one it ended goes here too, without telling it again.
    func keep(open: Set<RemoteSessionID>, detached: [RemoteDetachedSession], sequence: UInt64) async
    // Sessions without a request for the idle limit, or whose token expired, end, and osmatesd ends them.
    func sweep() async
    // Nothing more is taken, every answer ends, and the sessions are what the helper hands osmatesd.
    func drain() async -> [RemoteDetachedSession]
    // Local or This Network went off: every session ends, which osmatesd already did.
    func closeAll() async
}

// The listener reads nothing of a body that `screen` refuses (ADR-0150 points 4 and 9).
public protocol RemoteEndpoint: RemoteSessionHolder {
    func screen(_ head: HTTPHead) -> HTTPAnswer?
    func respond(to head: HTTPHead, body: Data, peer: String) async -> HTTPReply
}

// The Funnel name's MCP endpoint, which forgets the access tokens of grants osmatesd no longer has (ADR-0194).
public protocol CloudMCPEndpoint: RemoteEndpoint {
    func keepGrants(_ grants: Set<CloudGrantID>) async
}

// A listener the helper started, which it closes when Local goes off or it drains.
public protocol RemoteListener: Sendable {
    func close() async
}

// One agent session in osmatesd, over its own XPC session (ADR-0150 point 8).
public protocol RemoteSessionLink: Sendable {
    // As osmatesd opened it, or gave it back after a restart of osmatesd's session.
    var session: RemoteAgentSession { get }
    var service: any VirtualMachineService { get }
    var jobs: any JobService { get }
    var access: (any AgentAccessService)? { get }
    // What the Mac runs, which the session's instructions name where it limits machines (ADR-0164).
    var edition: (any EditionSource)? { get }
    // The organization's keys, which the session's instructions name (ADR-0195).
    var policy: (any ManagedPolicySource)? { get }
    // An older client's DELETE, 30 minutes idle or the token's expiry: osmatesd ends the session and its leases.
    func end() async
    // Only the XPC session closes; osmatesd keeps the agent session 2 minutes for the next helper.
    func close() async
}

public protocol RemoteSessionOpener: Sendable {
    // remoteTokenRefused for an unknown or expired token, remoteUnavailable while Local is off.
    func open(_ hello: RemoteAgentHello) async throws -> any RemoteSessionLink
    // The same refusals, without a session.
    func check(_ token: RemoteTokenDigest) async throws
    // A cloud client's access token: its grant and expiry, or remoteTokenRefused (ADR-0194).
    func checkCloud(_ token: RemoteTokenDigest) async throws -> CloudAccess
}

extension RemoteSessionOpener {
    // Only the Funnel's endpoint takes access tokens.
    public func checkCloud(_ token: RemoteTokenDigest) async throws -> CloudAccess {
        throw ServiceError.remoteTokenRefused
    }
}

// Writes one MCP line to a paired Mac; `end` closes its connection, with why when it was refused.
public struct DeviceSessionPeer: Sendable {
    public var send: @Sendable (Data) async -> Void
    public var end: @Sendable (DeviceRefusal?) async -> Void

    public init(
        send: @escaping @Sendable (Data) async -> Void, end: @escaping @Sendable (DeviceRefusal?) async -> Void
    ) {
        self.send = send
        self.end = end
    }
}

// One connection's hold on a paired Mac's session: a later connection that takes the session back has a later number,
// and what an earlier one does after that changes nothing.
public struct DeviceAttachment: Hashable, Sendable {
    public let session: RemoteSessionID
    public let number: UInt64

    public init(session: RemoteSessionID, number: UInt64) {
        self.session = session
        self.number = number
    }
}

// The agent sessions of paired Macs' `osmates mcp --mac`, one a command, without sockets (ADR-0151 point 6).
public protocol DeviceSessionEndpoint: RemoteSessionHolder {
    // A new session, or the one the command takes back; nothing goes to the Mac until `attach`.
    func open(_ hello: DeviceMCPHello, device: RemoteDeviceID, address: String) async throws -> DeviceAttachment
    // The server's lines go to `peer`, those answered while the connection was cut first.
    func attach(_ attachment: DeviceAttachment, peer: DeviceSessionPeer) async
    func receive(_ line: Data, on attachment: DeviceAttachment) async
    // The command's input ended: its running calls answer, then the session ends.
    func finish(_ attachment: DeviceAttachment) async
    // The connection was cut: the session waits 2 minutes for the command.
    func cut(_ attachment: DeviceAttachment) async
    // An unpaired Mac's sessions end.
    func endSessions(of device: RemoteDeviceID) async
}
