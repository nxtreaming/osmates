import Foundation
import NIOCore
import NIOHTTP1
import NIOTransportServices
import OSMatesApplication
import OSMatesDomain
import Synchronization

// HTTPS on 127.0.0.1:7333 for what the Funnel forwards: tailscaled hands over the client's TCP as it came, and TLS ends
// here under the certificate Tailscale issues for the name, as on the tailnet page (ADR-0194). Only loopback reaches the
// port, so a guest never does (ADR-0150 point 4).
public final class CloudWebListener: RemoteListener, Sendable {
    public enum Security: Sendable {
        case tls(TailnetIdentity)
        // Tests' plain TCP.
        case plain
    }

    // What a session's record says of where its client came from: tailscaled's loopback address tells nothing.
    public static let peer = "funnel"

    private let group: NIOTSEventLoopGroup
    private let channel: any Channel
    public let port: Int

    public init(
        host: String = CloudListener.host, port: Int = Int(CloudListener.port), security: Security,
        endpoint: any RemoteEndpoint, limits: RemoteHTTPServer.Limits = RemoteHTTPServer.Limits()
    ) async throws {
        let group = NIOTSEventLoopGroup(loopCount: 1)
        let open = RemoteHTTPServer.Count()
        var bootstrap = NIOTSListenerBootstrap(group: group)
            .serverChannelOption(NIOTSChannelOptions.allowLocalEndpointReuse, value: true)
        if case .tls(let identity) = security {
            bootstrap = bootstrap.tlsOptions(identity.serverOptions())
        }
        do {
            channel =
                try await bootstrap
                .childChannelInitializer { channel in
                    guard open.admit(below: limits.connections) else { return channel.close() }
                    channel.closeFuture.whenComplete { _ in open.release() }
                    return channel.eventLoop.makeCompletedFuture {
                        let pipeline = channel.pipeline.syncOperations
                        try pipeline.configureHTTPServerPipeline(withErrorHandling: true)
                        try pipeline.addHandler(
                            HTTPExchangeHandler(endpoint: endpoint, limits: limits, peer: Self.peer))
                    }
                }
                .bind(host: host, port: port).get()
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
        self.group = group
        self.port = channel.localAddress?.port ?? port
    }

    public func close() async {
        try? await channel.close()
        try? await group.shutdownGracefully()
    }
}
