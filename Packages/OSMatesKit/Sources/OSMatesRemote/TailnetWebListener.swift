import Foundation
import NIOCore
import NIOHTTP1
import NIOTransportServices
import Network
import OSMatesApplication
import OSMatesDomain
import os

// HTTPS on port 7332 for the browser at this Mac's tailnet name, with TLS ending here under Tailscale's certificate
// (ADR-0174). Before TLS a connection must have come to one of this Mac's tailnet addresses from the tailnet's range,
// and not from a machine network, as on the Device listener.
public final class TailnetWebListener: RemoteListener, Sendable {
    public enum Security: Sendable {
        case tls(TailnetIdentity)
        // Tests' plain TCP.
        case plain
    }

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote")

    // 100.64.0.0/10 and fd7a:115c:a1e0::/48, the ranges Tailscale gives its nodes.
    static let tailnetRanges = ["100.64.0.0/10", "fd7a:115c:a1e0::/48"].compactMap { IPRange($0) }

    private let group: NIOTSEventLoopGroup
    private let channel: any Channel
    private let machineNetworks: Shared<[IPRange]>
    public let port: Int

    // `admits` decides before TLS; nil is this Mac's tailnet addresses and its own filter of machine networks.
    public init(
        port: UInt16 = TailnetListener.port, security: Security, addresses: [OSMatesDomain.IPAddress],
        endpoint: any RemoteEndpoint, machineNetworks: [IPRange], admits: (@Sendable (DevicePeer) -> Bool)? = nil,
        limits: RemoteHTTPServer.Limits = RemoteHTTPServer.Limits(body: TailnetListener.maximumBody)
    ) async throws {
        let group = NIOTSEventLoopGroup(loopCount: 1)
        let networks = Shared(machineNetworks)
        let open = RemoteHTTPServer.Count()
        let admits =
            admits ?? { peer in
                Self.admits(
                    peer, addresses: addresses,
                    filter: DevicePeerFilter.make(
                        machineRanges: networks.withLock { $0 }, hostRanges: HostInterfaces.ranges(),
                        services: HostInterfaces.services()))
            }
        let parameters: NWParameters
        switch security {
        case .tls(let identity): parameters = NWParameters(tls: identity.serverOptions(), tcp: NWProtocolTCP.Options())
        case .plain: parameters = .tcp
        }
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = false
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port) ?? .any)
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
        do {
            channel = try await NIOTSListenerBootstrap(group: group)
                .childChannelInitializer { channel in
                    guard let connection = try? channel.syncOptions?.getOption(NIOTSChannelOptions.connection),
                        let peer = HostInterfaces.peer(of: connection), admits(peer)
                    else { return channel.close() }
                    guard open.admit(below: limits.connections) else { return channel.close() }
                    channel.closeFuture.whenComplete { _ in open.release() }
                    return channel.eventLoop.makeCompletedFuture {
                        let pipeline = channel.pipeline.syncOperations
                        try pipeline.configureHTTPServerPipeline(withErrorHandling: true)
                        try pipeline.addHandler(
                            HTTPExchangeHandler(
                                endpoint: endpoint, limits: limits, peer: RemoteHTTPServer.peer(of: channel)))
                    }
                }
                .withNWListener(listener).get()
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
        self.group = group
        self.machineNetworks = networks
        self.port = Int(listener.port?.rawValue ?? port)
    }

    // A tailnet peer to one of this Mac's tailnet addresses, and none of a machine network's.
    static func admits(_ peer: DevicePeer, addresses: [OSMatesDomain.IPAddress], filter: DevicePeerFilter) -> Bool {
        guard let local = peer.local, addresses.contains(local),
            tailnetRanges.contains(where: { $0.contains(peer.remote) })
        else { return false }
        return filter.admits(peer)
    }

    public func update(machineNetworks: [IPRange]) {
        self.machineNetworks.withLock { $0 = machineNetworks }
    }

    public func close() async {
        try? await channel.close()
        try? await group.shutdownGracefully()
    }
}
