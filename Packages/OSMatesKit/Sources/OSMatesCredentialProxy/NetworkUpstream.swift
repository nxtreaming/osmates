import Foundation
import Network
import OSMatesDomain
import Security
import Synchronization

// The service's connection: an NWConnection by the grant's host name with TLS 1.2 or later, ALPN http/1.1 and Network's
// own trust evaluation, never over loopback. Once it is ready, its remote address must pass the machine's address
// rules before a byte of the request goes (ADR-0160 point 5, ADR-0086 decision 9).
public struct NetworkUpstream: UpstreamConnecting {
    public static let connectWait = Duration.seconds(30)

    // Tests name another address for a host, anchors of their own and rules that let loopback through.
    public struct Testing: Sendable {
        public var endpoint: @Sendable (CredentialHost) -> NWEndpoint
        public var anchors: [Data]
        public var permits: @Sendable (OSMatesDomain.IPAddress, EgressPolicy) -> Bool

        public init(
            endpoint: @escaping @Sendable (CredentialHost) -> NWEndpoint, anchors: [Data],
            permits: @escaping @Sendable (OSMatesDomain.IPAddress, EgressPolicy) -> Bool
        ) {
            self.endpoint = endpoint
            self.anchors = anchors
            self.permits = permits
        }
    }

    private let testing: Testing?
    private let queue = DispatchQueue(label: "com.osmates.credential-proxy.upstream")

    public init() {
        testing = nil
    }

    public init(testing: Testing) {
        self.testing = testing
    }

    public func connect(to host: CredentialHost, policy: EgressPolicy) async throws -> any ByteChannel {
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(security, .TLSv12)
        sec_protocol_options_add_tls_application_protocol(security, "http/1.1")
        sec_protocol_options_set_tls_server_name(security, host.name)
        if let anchors = testing?.anchors {
            let certificates = anchors.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            sec_protocol_options_set_verify_block(
                security,
                { _, trust, complete in
                    let trust = sec_trust_copy_ref(trust).takeRetainedValue()
                    SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host.name as CFString))
                    SecTrustSetAnchorCertificates(trust, certificates as CFArray)
                    SecTrustSetAnchorCertificatesOnly(trust, true)
                    complete(SecTrustEvaluateWithError(trust, nil))
                }, queue)
        }
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        if testing == nil {
            parameters.prohibitedInterfaceTypes = [.loopback]
        }
        let endpoint =
            testing?.endpoint(host)
            ?? .hostPort(host: NWEndpoint.Host(host.name), port: NWEndpoint.Port(rawValue: host.port) ?? .https)
        let connection = NWConnection(to: endpoint, using: parameters)
        try await ready(connection, host: host)
        guard let remote = Self.address(of: connection.currentPath?.remoteEndpoint) else {
            connection.forceCancel()
            throw UpstreamFailure(.destinationUnavailable, "The service's address could not be read.")
        }
        let permitted = testing.map { $0.permits(remote, policy) } ?? policy.allowsUpstream(remote)
        guard permitted else {
            connection.forceCancel()
            throw UpstreamFailure(
                .destinationIPProhibited,
                "\(host.name) resolved to \(remote), which the machine's network access refuses.")
        }
        // The negotiated protocol, when there is one, is HTTP/1.1.
        if let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
            let negotiated = NetworkCredentialProxy.negotiatedProtocol(metadata.securityProtocolMetadata),
            negotiated != "http/1.1"
        {
            connection.forceCancel()
            throw UpstreamFailure(.tlsProtocolError, "The service chose \(negotiated) over HTTP/1.1.")
        }
        return ConnectionChannel(connection, queue: queue)
    }

    private func ready(_ connection: NWConnection, host: CredentialHost) async throws {
        let settled = Mutex(false)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            @Sendable func settle(_ result: Result<Void, UpstreamFailure>) {
                guard
                    settled.withLock({ settled in
                        defer { settled = true }
                        return !settled
                    })
                else { return }
                if case .failure = result { connection.forceCancel() }
                continuation.resume(with: result)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    settle(.success(()))
                case .failed(let error), .waiting(let error):
                    settle(.failure(Self.failure(error, host: host)))
                case .cancelled:
                    settle(.failure(UpstreamFailure(.destinationUnavailable, "The service's connection ended.")))
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + Self.connectWait.timeInterval) {
                settle(.failure(UpstreamFailure(.connectionTimeout, "\(host.name) did not answer within 30 seconds.")))
            }
        }
        connection.stateUpdateHandler = nil
    }

    static func failure(_ error: NWError, host: CredentialHost) -> UpstreamFailure {
        switch error {
        case .tls(let status):
            let certificate: Set<OSStatus> = [
                errSSLBadCert, errSSLXCertChainInvalid, errSSLUnknownRootCert, errSSLNoRootCert, errSSLCertExpired,
                errSSLCertNotYetValid, errSSLHostNameMismatch, errSecNotTrusted,
            ]
            return certificate.contains(status)
                ? UpstreamFailure(.tlsCertificateError, "\(host.name)'s certificate was not trusted.")
                : UpstreamFailure(.tlsProtocolError, "TLS with \(host.name) failed (\(status)).")
        case .dns:
            return UpstreamFailure(.destinationUnavailable, "\(host.name) did not resolve.")
        case .posix(.ECONNREFUSED):
            return UpstreamFailure(.connectionRefused, "\(host.name) refused the connection.")
        default:
            return UpstreamFailure(.destinationUnavailable, "\(host.name) could not be reached: \(error).")
        }
    }

    static func address(of endpoint: NWEndpoint?) -> OSMatesDomain.IPAddress? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let address): return OSMatesDomain.IPAddress("\(address)")
        case .ipv6(let address): return OSMatesDomain.IPAddress(String("\(address)".prefix { $0 != "%" }))
        default: return nil
        }
    }
}
