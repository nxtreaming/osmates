import Foundation
import NIOCore
import NIOHTTP1
import NIOTransportServices
import NIOWebSocket
import Network
import OSMatesDomain
import Synchronization

// The host's key is pinned except while pairing (ADR-0151 point 5).
public final class DeviceDialer: Sendable {
    public enum Security: Sendable {
        case tls(DeviceIdentity)
        // Tests' plain TCP, where the host's key is what `host` says.
        case plain(host: Data)
    }

    private let group = NIOTSEventLoopGroup(loopCount: 1)
    private let security: Security
    private let limit: Duration

    public init(security: Security, limit: Duration = .seconds(15)) {
        self.security = security
        self.limit = limit
    }

    deinit {
        group.shutdownGracefully { _ in }
    }

    public func connect(_ dial: RemoteDial) async throws -> DeviceConnection {
        let address: DeviceAddress
        do {
            address = try DeviceAddress(dial.address)
        } catch {
            throw DeviceDialFailure.unreachable(error.description)
        }
        let seen = Mutex<Data?>(nil)
        let upgraded = Once<DeviceSocket>()
        var bootstrap = NIOTSConnectionBootstrap(group: group).connectTimeout(RemoteHTTPServer.timeAmount(limit))
        switch security {
        case .tls(let identity):
            bootstrap = bootstrap.tlsOptions(
                DeviceTLS.client(identity, pin: dial.pin) { spki in seen.withLock { $0 = spki } })
        case .plain(let host):
            seen.withLock { $0 = host }
        }
        let connecting = bootstrap.channelInitializer { channel in
            let upgrader = NIOWebSocketClientUpgrader(
                maxFrameSize: DeviceProtocol.maximumLine, automaticErrorHandling: true
            ) { channel, _ in
                do {
                    // The host's opening is the view's one text frame.
                    let framing: DeviceFraming = dial.route.route == .view ? .binary(textFirst: 1) : .text
                    upgraded.succeed(try DeviceSocket.install(on: channel, masks: true, framing: framing))
                } catch {
                    upgraded.fail(error)
                }
                return channel.eventLoop.makeSucceededVoidFuture()
            }
            return channel.eventLoop.makeCompletedFuture {
                // The view's opening can come in the read that brings the 101.
                try channel.pipeline.syncOperations.addHTTPClientHandlers(
                    leftOverBytesStrategy: .forwardBytes,
                    withClientUpgrade: (upgraders: [upgrader], completionHandler: { _ in }))
            }
        }
        let channel: any Channel
        do {
            channel = try await connecting.connect(endpoint: Self.endpoint(address)).get()
        } catch {
            throw Self.failure(error, pinned: dial.pin != nil)
        }
        channel.closeFuture.whenComplete { _ in
            upgraded.fail(DeviceDialFailure.unreachable("the connection closed before its WebSocket opened"))
        }
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: Self.hostField(address))
        headers.add(name: DeviceProtocol.versionField, value: String(DeviceProtocol.version))
        headers.add(name: "Content-Length", value: "0")
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: dial.route.target, headers: headers)
        channel.write(HTTPClientRequestPart.head(head), promise: nil)
        try? await channel.writeAndFlush(HTTPClientRequestPart.end(nil)).get()
        let timeout = channel.eventLoop.scheduleTask(in: RemoteHTTPServer.timeAmount(limit)) {
            upgraded.fail(DeviceDialFailure.unreachable("its WebSocket didn't open in time"))
            channel.close(promise: nil)
        }
        defer { timeout.cancel() }
        let socket = try await upgraded.value
        guard let host = seen.withLock({ $0 }) else {
            try? await channel.close()
            throw DeviceDialFailure.unreachable("it showed no key")
        }
        return DeviceConnection(channel: socket, hostSPKI: host)
    }

    static func endpoint(_ address: DeviceAddress) -> NWEndpoint {
        switch address {
        case .host(let host, let port):
            .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any)
        case .service(let name):
            .service(name: name, type: DeviceProtocol.serviceType, domain: "local.", interface: nil)
        }
    }

    static func hostField(_ address: DeviceAddress) -> String {
        switch address {
        case .host(let host, let port): host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        case .service(let name): name.replacingOccurrences(of: " ", with: "-") + ".local"
        }
    }

    static func failure(_ error: any Error, pinned: Bool) -> DeviceDialFailure {
        if let error = error as? NWError {
            switch error {
            case .tls where pinned: return .keyChanged
            case .posix(let code): return .unreachable(String(cString: strerror(code.rawValue)))
            default: return .unreachable(error.debugDescription)
            }
        }
        return .unreachable(String(describing: error))
    }
}

// A value set once, which waiters get, whoever sets it first.
final class Once<Value: Sendable>: Sendable {
    private let state = Mutex<(result: Result<Value, any Error>?, waiters: [CheckedContinuation<Value, any Error>])>(
        (nil, []))

    func succeed(_ value: Value) {
        complete(.success(value))
    }

    func fail(_ error: any Error) {
        complete(.failure(error))
    }

    private func complete(_ result: Result<Value, any Error>) {
        let waiters = state.withLock { state -> [CheckedContinuation<Value, any Error>] in
            guard state.result == nil else { return [] }
            state.result = result
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    var value: Value {
        get async throws {
            try await withCheckedThrowingContinuation { continuation in
                let result = state.withLock { state -> Result<Value, any Error>? in
                    if state.result == nil {
                        state.waiters.append(continuation)
                    }
                    return state.result
                }
                if let result {
                    continuation.resume(with: result)
                }
            }
        }
    }
}
