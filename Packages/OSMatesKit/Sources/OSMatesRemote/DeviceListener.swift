import Foundation
import NIOCore
import NIOHTTP1
import NIOTransportServices
import NIOWebSocket
import Network
import OSMatesApplication
import OSMatesDomain
import Synchronization
import os

// Machine networks' peers close before TLS (ADR-0151 point 2).
public final class DeviceListener: RemoteListener, Sendable {
    public enum Security: Sendable {
        case tls(DeviceIdentity)
        // Tests' plain TCP, where the peer's key is what `peer` says.
        case plain(peer: @Sendable (_ address: String) -> Data?)
    }

    public struct Limits: Sendable {
        public var connections: Int
        // The upgrade's request, its head included, comes within this.
        public var request: Duration

        public init(connections: Int = 64, request: Duration = .seconds(10)) {
            self.connections = connections
            self.request = request
        }
    }

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote")

    private let group: NIOTSEventLoopGroup
    private let channel: any Channel
    private let trust: DeviceTrust
    private let machineNetworks: Shared<[IPRange]>
    private let open: RemoteHTTPServer.Count
    // Each paired Mac's connections, which its unpairing closes.
    private let connections: Shared<[ObjectIdentifier: Connection]>

    struct Connection: Sendable {
        var fingerprint: DeviceFingerprint
        var device: RemoteDeviceID?
        var socket: DeviceSocket
    }
    public let port: Int

    // `admits` decides before TLS; nil is the Mac's own filter of machine networks.
    public init(
        port: UInt16 = DeviceProtocol.port, security: Security, host: DeviceHost, advertises: Bool,
        state: RemoteHelperState, admits: (@Sendable (DevicePeer) -> Bool)? = nil, limits: Limits = Limits()
    ) async throws {
        let group = NIOTSEventLoopGroup(loopCount: 1)
        let trust = host.trust
        trust.update(paired: state.paired, pairingUntil: state.pairingUntil)
        let machineNetworks = Shared<[IPRange]>(state.machineNetworks)
        let open = RemoteHTTPServer.Count()
        let connections = Shared<[ObjectIdentifier: Connection]>([:])
        let admits =
            admits ?? { peer in
                DevicePeerFilter.make(
                    machineRanges: machineNetworks.withLock { $0 }, hostRanges: HostInterfaces.ranges(),
                    services: HostInterfaces.services()
                ).admits(peer)
            }
        let parameters: NWParameters
        switch security {
        case .tls(let identity):
            parameters = NWParameters(tls: DeviceTLS.server(identity, trust: trust), tcp: NWProtocolTCP.Options())
        case .plain:
            parameters = .tcp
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
        if advertises {
            listener.service = NWListener.Service(
                name: nil, type: DeviceProtocol.serviceType, domain: nil,
                txtRecord: NWTXTRecord(DeviceProtocol.textRecord))
        }
        do {
            channel = try await NIOTSListenerBootstrap(group: group)
                .childChannelInitializer { channel in
                    // Before TLS: Network.framework knows the peer and its interface while the connection is unstarted.
                    guard
                        let connection = try? channel.syncOptions?.getOption(NIOTSChannelOptions.connection),
                        let peer = HostInterfaces.peer(of: connection), admits(peer)
                    else { return channel.close() }
                    guard open.admit(below: limits.connections) else { return channel.close() }
                    let address = "\(peer.remote):\(Self.port(of: connection))"
                    let key = ObjectIdentifier(channel)
                    channel.closeFuture.whenComplete { _ in
                        open.release()
                        connections.withLock { _ = $0.removeValue(forKey: key) }
                    }
                    let deadline = channel.eventLoop.scheduleTask(in: RemoteHTTPServer.timeAmount(limits.request)) {
                        channel.close(promise: nil)
                    }
                    // No HTTP answer once the WebSocket is up: it goes before the upgrade replays what came after.
                    let notARoute = NotARoute()
                    let upgrader = NIOWebSocketServerUpgrader(
                        maxFrameSize: DeviceProtocol.maximumLine, automaticErrorHandling: true,
                        shouldUpgrade: { channel, head in
                            let route = DeviceProtocol.Route(rawValue: Self.path(head.uri))
                            return channel.eventLoop.makeSucceededFuture(
                                route != nil && head.method == .GET ? HTTPHeaders() : nil)
                        },
                        upgradePipelineHandler: { channel, head in
                            deadline.cancel()
                            guard let route = DeviceProtocol.Route(rawValue: Self.path(head.uri)),
                                let spki = Self.peerKey(of: channel, security: security, address: address)
                            else { return channel.close() }
                            let version = head.headers.first(name: DeviceProtocol.versionField).flatMap { Int($0) }
                            do {
                                // A view's device sends only binary messages.
                                let socket = try DeviceSocket.install(
                                    on: channel, masks: false,
                                    framing: route == .view ? .binary(textFirst: 0) : .text)
                                let identity = DevicePeerIdentity(spki: spki, address: address)
                                connections.withLock {
                                    $0[key] = Connection(
                                        fingerprint: identity.fingerprint,
                                        device: trust.device(of: identity.fingerprint), socket: socket)
                                }
                                Task {
                                    await host.serve(
                                        route, version: version, channel: socket, peer: identity, target: head.uri)
                                    try? await channel.close()
                                }
                                return channel.eventLoop.makeSucceededVoidFuture()
                            } catch {
                                return channel.eventLoop.makeFailedFuture(error)
                            }
                        })
                    return channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.configureHTTPServerPipeline(
                            withServerUpgrade: (
                                upgraders: [upgrader],
                                completionHandler: { context in
                                    context.pipeline.syncOperations.removeHandler(notARoute, promise: nil)
                                }
                            ))
                        try channel.pipeline.syncOperations.addHandler(notARoute)
                    }
                }
                .withNWListener(listener).get()
        } catch {
            try? await group.shutdownGracefully()
            throw error
        }
        self.group = group
        self.trust = trust
        self.machineNetworks = machineNetworks
        self.open = open
        self.connections = connections
        self.port = Int(listener.port?.rawValue ?? port)
    }

    // Unpaired keys close once no window is open; one that paired in the window stays.
    public func update(_ state: RemoteHelperState) {
        update(state, at: .now)
    }

    func update(_ state: RemoteHelperState, at now: Date) {
        trust.update(paired: state.paired, pairingUntil: state.pairingUntil)
        machineNetworks.withLock { $0 = state.machineNetworks }
        let paired = Dictionary(state.paired.map { ($0.fingerprint, $0.id) }) { first, _ in first }
        let pairing = state.pairingUntil.map { now < $0 } ?? false
        let gone = connections.withLock { connections in
            var gone: [DeviceSocket] = []
            for (key, connection) in connections {
                if let device = paired[connection.fingerprint], connection.device == nil || connection.device == device
                {
                    connections[key]?.device = device
                } else if connection.device != nil || !pairing {
                    gone.append(connection.socket)
                }
            }
            return gone
        }
        for socket in gone {
            socket.closeUnpaired()
        }
    }

    public var connectionCount: Int { open.current }

    public func close() async {
        try? await channel.close()
        try? await group.shutdownGracefully()
    }

    static func path(_ target: String) -> String {
        String(target.prefix { $0 != "?" && $0 != "#" })
    }

    private static func port(of connection: NWConnection) -> UInt16 {
        if case .hostPort(_, let port) = connection.endpoint { port.rawValue } else { 0 }
    }

    // The client certificate's key, which the handshake checked against the trust.
    private static func peerKey(of channel: any Channel, security: Security, address: String) -> Data? {
        switch security {
        case .plain(let peer):
            return peer(address)
        case .tls:
            guard
                let metadata = try? channel.syncOptions?.getOption(
                    NIOTSChannelOptions.metadata(NWProtocolTLS.definition)) as? NWProtocolTLS.Metadata,
                let leaf = DeviceKey.leaf(of: metadata.securityProtocolMetadata)
            else { return nil }
            return DeviceKey.spki(of: leaf)
        }
    }
}

// A request that is no route's WebSocket gets 404, and the connection closes.
private final class NotARoute: ChannelInboundHandler, RemovableChannelHandler, Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .end = unwrapInboundIn(data) else { return }
        var headers = HTTPHeaders()
        headers.add(name: "Content-Length", value: "0")
        headers.add(name: "Connection", value: "close")
        context.write(
            wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .notFound, headers: headers))),
            promise: nil)
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in channel.close(promise: nil) }
    }
}

// A value behind a lock that closures can share.
final class Shared<Value: Sendable>: Sendable {
    private let value: Mutex<Value>

    init(_ value: Value) {
        self.value = Mutex(value)
    }

    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        value.withLock { body(&$0) }
    }
}
