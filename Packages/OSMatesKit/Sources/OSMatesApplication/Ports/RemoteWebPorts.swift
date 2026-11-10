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
