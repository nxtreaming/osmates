import Foundation
import OSMatesDomain

// Where the Tailnet listener gets its name and certificate; the helper asks only while the person has it on.
public protocol TailnetSource: Sendable {
    func status() async throws(TailnetProblem) -> TailnetSelf
    // The chain and key as PEM, which Tailscale renews by itself as the certificate nears its end.
    func certificate(for name: TailnetName) async throws(TailnetProblem) -> String
}

// The VAPID key pair: the public point the browser subscribes with, and ES256 signatures in JWS's raw form.
public protocol PushSigner: Sendable {
    func publicKey() throws -> Data
    func sign(_ data: Data) throws -> Data
}

// One POST to a push service; the status is all that is read of its answer.
public protocol PushTransport: Sendable {
    func post(_ body: Data, to url: URL, headers: [HTTPField]) async throws -> Int
}

// What forwards a port of the Funnel name now, as Tailscale's serve config says (ADR-0194).
public struct FunnelPort: Hashable, Sendable {
    // A raw TCP forward's target, such as 127.0.0.1:7333.
    public var forward: String?
    public var terminatesTLS: Bool
    // An HTTPS or HTTP server, which a TCP forward can't share the port with.
    public var servesWeb: Bool
    // Open to the internet, not the tailnet alone.
    public var funnel: Bool

    public init(forward: String? = nil, terminatesTLS: Bool = false, servesWeb: Bool = false, funnel: Bool = false) {
        self.forward = forward
        self.terminatesTLS = terminatesTLS
        self.servesWeb = servesWeb
        self.funnel = funnel
    }

    // The raw forward OSMates adds, and nothing else on the port.
    public func isOSMates(_ record: FunnelRecord) -> Bool {
        forward == record.forward && !terminatesTLS && !servesWeb
    }

    // What the person reads of someone else's use of the port.
    public var description: String {
        if servesWeb { return "a web server" }
        if let forward { return "a forward to \(forward)" }
        return "something else"
    }
}

// Tailscale's documented `tailscale funnel` and `tailscale serve` commands; OSMates changes nothing but the TCP forward
// it adds on its port (ADR-0194).
public protocol FunnelControl: Sendable {
    // Asked at each start, since the person may change the tailnet's policy while the tailnet page serves.
    func allowsFunnel() async throws(CloudProblem) -> Bool
    // Nil when nothing serves the port.
    func port(_ port: UInt16, of name: TailnetName) async throws(CloudProblem) -> FunnelPort?
    func add(_ record: FunnelRecord) async throws(CloudProblem)
    // Public exposure first, then the forward.
    func remove(_ record: FunnelRecord) async throws(CloudProblem)
}

// A client ID metadata document, fetched from its HTTPS URL with no redirect, within its size (ADR-0194).
public protocol ClientDocumentSource: Sendable {
    func document(_ url: String) async throws -> Data
}
