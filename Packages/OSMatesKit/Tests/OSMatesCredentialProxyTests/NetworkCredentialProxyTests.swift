import Foundation
import Network
import OSMatesApplication
import OSMatesDomain
import Security
import Synchronization
import Testing

@testable import OSMatesCredentialProxy

// The proxy over loopback with TLS both ways: a test service on 127.0.0.1 whose certificate the test authority issued,
// and clients that trust the authority as the guest does once it is installed.
@Suite(.serialized, .timeLimit(.minutes(1))) final class NetworkCredentialProxyTests: @unchecked Sendable {
    typealias F = ProxyFixtures

    let folder = FileManager.default.temporaryDirectory.appending(path: "proxy-\(UUID().uuidString)")
    let queue = DispatchQueue(label: "proxy-tests")
    let authority: KeychainAuthority
    let service = Mutex<NWListener?>(nil)

    init() throws {
        authority = KeychainAuthority(folder: folder, key: try MemoryAuthorityKey())
    }

    deinit {
        service.withLock { $0?.cancel() }
        try? FileManager.default.removeItem(at: folder)
    }

    // Answers 200 with what it read when the value came in Authorization, 401 otherwise.
    func startService() async throws -> UInt16 {
        let leaf = try authority.leaf(
            for: [F.host.name], gateway: OSMatesDomain.IPAddress("127.0.0.1")!, lifetime: 86400)
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, leaf.identity)
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        let parameters = NWParameters(tls: tls)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        service.withLock { $0 = listener }
        let queue = queue
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            let channel = ConnectionChannel(connection, queue: queue)
            Task {
                let reader = ChannelReader(channel, wait: .seconds(5))
                while let (head, _) = try? await reader.head({ bytes throws(HTTPRefusal) in
                    try HTTPMessageReader.requestHead(bytes).map { (($0.head, $0.framing), $0.consumed) }
                }) {
                    let authorized = head.fields.contains {
                        $0.isNamed("Authorization") && $0.value == Array("Bearer ".utf8) + Array(F.tokenValue)
                    }
                    let echoed = head.fields.map { "\($0.name): \(String(decoding: $0.value, as: UTF8.self))" }
                        .joined(separator: "\n")
                    let status = authorized ? "200 OK" : "401 Unauthorized"
                    try? await channel.write(
                        Array("HTTP/1.1 \(status)\r\nContent-Length: \(echoed.utf8.count)\r\n\r\n\(echoed)".utf8))
                }
                channel.cancel()
            }
        }
        return try await Self.port(of: listener, queue: queue)
    }

    // The listener's port once it is ready; its failure, or 10 seconds, throws.
    static func port(of listener: NWListener, queue: DispatchQueue) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, any Error>) in
            let settled = Mutex(false)
            @Sendable func settle(_ result: Result<UInt16, any Error>) {
                guard
                    settled.withLock({ done in
                        defer { done = true }
                        return !done
                    })
                else { return }
                continuation.resume(with: result)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = listener.port?.rawValue { settle(.success(port)) }
                case .failed(let error), .waiting(let error):
                    settle(.failure(error))
                default:
                    break
                }
            }
            listener.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 10) { settle(.failure(ChannelTimeout())) }
        }
    }

    func proxy(servicePort: UInt16) throws -> NetworkCredentialProxy {
        let anchor = try authority.load().certificate
        return NetworkCredentialProxy(
            authority: authority,
            connector: NetworkUpstream(
                testing: NetworkUpstream.Testing(
                    endpoint: { _ in .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: servicePort)!) },
                    anchors: [anchor], permits: { _, _ in true })))
    }

    func plan() -> CredentialPlan {
        CredentialPlan(
            machine: F.machine, gateway: OSMatesDomain.IPAddress("192.168.64.1")!, entries: F.entries(),
            policy: EgressPolicy(mode: .open))
    }

    // A free port on 127.0.0.1, which the client then connects from: the system picks it for a socket bound and closed.
    func freePort() async throws -> UInt16 {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw POSIXError(.EBADF) }
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, length) }
        }
        guard bound == 0 else { throw POSIXError(.EADDRINUSE) }
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
        }
        guard named == 0 else { throw POSIXError(.EINVAL) }
        return UInt16(bigEndian: address.sin_port)
    }

    struct Client {
        var channel: ConnectionChannel?
        var chain: [Data]
    }

    // A guest's client from `localPort`: it trusts the authority, offers `alpn`, and names `serverName`.
    func connect(
        to port: UInt16, from localPort: UInt16, serverName: String = F.host.name, alpn: [String] = ["http/1.1"],
        trustsAnything: Bool = false
    ) async throws -> Client {
        let anchor = try #require(SecCertificateCreateWithData(nil, try authority.load().certificate as CFData))
        let tls = NWProtocolTLS.Options()
        let security = tls.securityProtocolOptions
        sec_protocol_options_set_tls_server_name(security, serverName)
        for name in alpn { sec_protocol_options_add_tls_application_protocol(security, name) }
        let chain = Mutex<[Data]>([])
        sec_protocol_options_set_verify_block(
            security,
            { _, trust, complete in
                let trust = sec_trust_copy_ref(trust).takeRetainedValue()
                chain.withLock {
                    $0 = (SecTrustCopyCertificateChain(trust) as? [SecCertificate] ?? []).map {
                        SecCertificateCopyData($0) as Data
                    }
                }
                guard !trustsAnything else { return complete(true) }
                SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, serverName as CFString))
                SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
                SecTrustSetAnchorCertificatesOnly(trust, true)
                SecTrustSetNetworkFetchAllowed(trust, false)
                complete(SecTrustEvaluateWithError(trust, nil))
            }, queue)
        let parameters = NWParameters(tls: tls)
        parameters.requiredLocalEndpoint = .hostPort(
            host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: localPort)!)
        parameters.allowLocalEndpointReuse = true
        let connection = NWConnection(
            to: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!), using: parameters)
        let queue = queue
        let ready: Bool = await withCheckedContinuation { continuation in
            let settled = Mutex(false)
            @Sendable func settle(_ ready: Bool) {
                guard
                    settled.withLock({ done in
                        defer { done = true }
                        return !done
                    })
                else { return }
                continuation.resume(returning: ready)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: settle(true)
                case .failed, .cancelled, .waiting: settle(false)
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 10) { settle(false) }
        }
        if !ready { connection.forceCancel() }
        return Client(channel: ready ? ConnectionChannel(connection, queue: queue) : nil, chain: chain.withLock { $0 })
    }

    @Test func aGuestGetsThroughWithThePlaceholderAlone() async throws {
        let proxy = try proxy(servicePort: try await startService())
        let listener = try await proxy.serve(plan())
        let local = try await freePort()
        try await proxy.admit(sourcePort: local, host: F.host, machine: F.machine)
        let client = try await connect(to: listener.port, from: local)
        let channel = try #require(client.channel)
        try await channel.write(
            Array(
                "GET /me HTTP/1.1\r\nHost: api.example.com\r\nAuthorization: Bearer \(F.tokenPlaceholder)\r\n\r\n".utf8)
        )
        let reader = ChannelReader(channel, wait: .seconds(10))
        let response = try #require(try await GuestResponse.read(from: reader))
        #expect(response.head.status == 200)
        #expect(response.text.contains("Authorization: Bearer \(F.tokenPlaceholder)"))
        #expect(!response.text.contains(String(decoding: F.tokenValue, as: UTF8.self)))
        channel.cancel()
        await proxy.stop(machine: F.machine)
    }

    @Test func servesTheLeafThenTheAuthority() async throws {
        let proxy = try proxy(servicePort: try await startService())
        let listener = try await proxy.serve(plan())
        let local = try await freePort()
        try await proxy.admit(sourcePort: local, host: F.host, machine: F.machine)
        let client = try await connect(to: listener.port, from: local)
        #expect(client.channel != nil)
        #expect(client.chain.count == 2)
        #expect(client.chain.last == (try authority.load().certificate))
        client.channel?.cancel()
        await proxy.stop(machine: F.machine)
    }

    // The worker routes a server name without case or its root label's dot, so osmatesd takes it so too.
    @Test func takesTheServerNameAsTheWorkerRoutesIt() {
        #expect(NetworkCredentialProxy.serves(serverName: "API.example.com.", F.host))
        #expect(NetworkCredentialProxy.serves(serverName: "api.example.com", F.host))
        #expect(!NetworkCredentialProxy.serves(serverName: "git.example.com", F.host))
        #expect(!NetworkCredentialProxy.serves(serverName: "api.example.com..", F.host))
        #expect(!NetworkCredentialProxy.serves(serverName: nil, F.host))
    }

    @Test func closesAConnectionNoWorkerAdmitted() async throws {
        let proxy = try proxy(servicePort: try await startService())
        let listener = try await proxy.serve(plan())
        let client = try await connect(to: listener.port, from: try await freePort())
        #expect(client.channel == nil)
        await proxy.stop(machine: F.machine)
    }

    @Test func closesAnotherServerNameThanTheAdmittedHost() async throws {
        let proxy = try proxy(servicePort: try await startService())
        var plan = plan()
        plan.entries[1].uses = [CredentialUse(host: CredentialHost(name: "git.example.com"), place: .basic)]
        let listener = try await proxy.serve(plan)
        let local = try await freePort()
        try await proxy.admit(sourcePort: local, host: F.host, machine: F.machine)
        let client = try await connect(
            to: listener.port, from: local, serverName: "git.example.com", trustsAnything: true)
        if let channel = client.channel {
            // The handshake may finish on the client's side before the proxy reads the name and closes.
            // Closed or reset, before any byte.
            #expect((try? await channel.read(within: .seconds(5))) == nil)
        }
        await proxy.stop(machine: F.machine)
    }

    @Test func anHTTP2OnlyClientIsClosed() async throws {
        let proxy = try proxy(servicePort: try await startService())
        let listener = try await proxy.serve(plan())
        let local = try await freePort()
        try await proxy.admit(sourcePort: local, host: F.host, machine: F.machine)
        let client = try await connect(to: listener.port, from: local, alpn: ["h2"])
        if let channel = client.channel {
            // Closed or reset, before any byte.
            #expect((try? await channel.read(within: .seconds(5))) == nil)
        }
        await proxy.stop(machine: F.machine)
    }

    @Test func refusesAdmissionForAHostItDoesNotServe() async throws {
        let proxy = try proxy(servicePort: try await startService())
        _ = try await proxy.serve(plan())
        await #expect(throws: ServiceError.self) {
            try await proxy.admit(sourcePort: 1234, host: CredentialHost(name: "other.example.com"), machine: F.machine)
        }
        await #expect(throws: ServiceError.self) {
            try await proxy.admit(sourcePort: 1234, host: F.host, machine: VirtualMachineID())
        }
        await proxy.stop(machine: F.machine)
    }

    @Test func keepsItsListenerUntilTheHostsChange() async throws {
        let proxy = try proxy(servicePort: try await startService())
        let first = try await proxy.serve(plan())
        var changed = plan()
        changed.entries[0].value = Data("another-value-1".utf8)
        #expect(try await proxy.serve(changed).port == first.port)
        changed.entries[0].uses.append(
            CredentialUse(host: CredentialHost(name: "upload.example.com"), place: .header(field: "X-Key", prefix: nil))
        )
        let second = try await proxy.serve(changed)
        #expect(second.port != first.port)
        #expect(second.hosts.contains(CredentialHost(name: "upload.example.com")))
        await proxy.stop(machine: F.machine)
    }

    @Test func aServiceAtAnAddressTheRulesRefuseGets502() async throws {
        let servicePort = try await startService()
        let anchor = try authority.load().certificate
        let proxy = NetworkCredentialProxy(
            authority: authority,
            connector: NetworkUpstream(
                testing: NetworkUpstream.Testing(
                    endpoint: { _ in .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: servicePort)!) },
                    anchors: [anchor], permits: { address, policy in policy.allowsUpstream(address) })))
        let listener = try await proxy.serve(plan())
        let local = try await freePort()
        try await proxy.admit(sourcePort: local, host: F.host, machine: F.machine)
        let channel = try #require(try await connect(to: listener.port, from: local).channel)
        try await channel.write(
            Array("GET / HTTP/1.1\r\nHost: api.example.com\r\nAuthorization: Bearer \(F.tokenPlaceholder)\r\n\r\n".utf8)
        )
        let response = try #require(try await GuestResponse.read(from: ChannelReader(channel, wait: .seconds(10))))
        #expect(response.head.status == 502)
        #expect(response.value("Proxy-Status")?.contains("destination_ip_prohibited") == true)
        await proxy.stop(machine: F.machine)
    }
}
