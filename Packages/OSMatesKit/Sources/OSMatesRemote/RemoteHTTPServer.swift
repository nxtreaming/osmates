import Foundation
import NIOCore
import NIOHTTP1
import NIOTransportServices
import NIOWebSocket
import Network
import OSMatesApplication
import OSMatesDomain
import Synchronization

// HTTP/1.1 through SwiftNIO on Network.framework (ADR-0150 point 4).
public final class RemoteHTTPServer: RemoteListener, Sendable {
    public struct Limits: Sendable {
        public var connections: Int
        public var body: Int
        // A connection waiting for a request, its head included, closes after this long.
        public var idle: Duration
        // A request's body ends this long after its head, else the answer is 408 and the connection closes.
        public var request: Duration
        // A quiet stream gets its heartbeat this often.
        public var keepAlive: Duration

        public init(
            connections: Int = 256, body: Int = 16 << 20, idle: Duration = .seconds(120),
            request: Duration = .seconds(30), keepAlive: Duration = .seconds(15)
        ) {
            self.connections = connections
            self.body = body
            self.idle = idle
            self.request = request
            self.keepAlive = keepAlive
        }
    }

    // The connections open now, which the limit counts.
    final class Count: Sendable {
        private let value = Mutex(0)

        func admit(below limit: Int) -> Bool {
            value.withLock { value in
                guard value < limit else { return false }
                value += 1
                return true
            }
        }

        func release() {
            value.withLock { $0 -= 1 }
        }

        var current: Int { value.withLock { $0 } }
    }

    private let group: NIOTSEventLoopGroup
    private let channel: any Channel

    // The port it listens on, which a port of 0 picks.
    public let port: Int

    public init(host: String, port: Int, endpoint: any RemoteEndpoint, limits: Limits = Limits()) async throws {
        let group = NIOTSEventLoopGroup(loopCount: 1)
        let open = Count()
        do {
            channel = try await NIOTSListenerBootstrap(group: group)
                .serverChannelOption(NIOTSChannelOptions.allowLocalEndpointReuse, value: true)
                .childChannelInitializer { channel in
                    guard open.admit(below: limits.connections) else { return channel.close() }
                    channel.closeFuture.whenComplete { _ in open.release() }
                    return channel.eventLoop.makeCompletedFuture {
                        let pipeline = channel.pipeline.syncOperations
                        try pipeline.configureHTTPServerPipeline(withErrorHandling: true)
                        try pipeline.addHandler(
                            HTTPExchangeHandler(endpoint: endpoint, limits: limits, peer: Self.peer(of: channel)))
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

    // The listener closes, and so does every connection it took.
    public func close() async {
        try? await channel.close()
        try? await group.shutdownGracefully()
    }

    static func timeAmount(_ duration: Duration) -> TimeAmount {
        let (seconds, attoseconds) = duration.components
        return .nanoseconds(seconds * 1_000_000_000 + attoseconds / 1_000_000_000)
    }

    // 127.0.0.1:52144 or [::1]:52144, as osmatesd records a remote session's address. The connection hasn't started
    // yet, so only its endpoint names the peer: the channel's remote address comes once it is ready.
    static func peer(of channel: any Channel) -> String {
        guard let connection = try? channel.syncOptions?.getOption(NIOTSChannelOptions.connection),
            case .hostPort(let host, let port) = connection.endpoint
        else { return "unknown" }
        switch host {
        case .ipv4(let address): return "\(address):\(port)"
        case .ipv6(let address): return "[\(String(describing: address).prefix { $0 != "%" })]:\(port)"
        default: return "unknown"
        }
    }
}

// Only a request whose head was taken and whose body came in time runs without a deadline.
final class HTTPExchangeHandler: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private enum Phase {
        case waiting
        case reading(HTTPHead, keepAlive: Bool)
        case refused
        case serving
    }

    private let endpoint: any RemoteEndpoint
    private let limits: RemoteHTTPServer.Limits
    private let peer: String
    private var phase = Phase.waiting
    private var body: [UInt8] = []
    private var deadline: Scheduled<Void>?
    private var isOpen = true
    private var reply: HTTPReplyStream?
    // Requests that began, so that a pipelined request read before the last one's end was seen keeps its phase.
    private var requests = 0

    init(endpoint: any RemoteEndpoint, limits: RemoteHTTPServer.Limits, peer: String) {
        self.endpoint = endpoint
        self.limits = limits
        self.peer = peer
    }

    func handlerAdded(context: ChannelHandlerContext) {
        expect(limits.idle, on: context.channel)
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        deadline?.cancel()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let request):
            if case .refused = phase { return }
            let head = HTTPHead(
                method: request.method.rawValue, target: request.uri,
                fields: request.headers.map { HTTPField($0.name, $0.value) })
            body = []
            if let refusal = endpoint.screen(head) {
                refuse(refusal, context: context)
                return
            }
            let length = request.headers.first(name: "Content-Length").flatMap { $0.isASCIIDigits() ? Int($0) : nil }
            if let length, length > limits.body {
                refuse(HTTPAnswer(status: 413), context: context)
                return
            }
            phase = .reading(head, keepAlive: request.isKeepAlive)
            expect(limits.request, on: context.channel)
            if request.headers.first(name: "Expect")?.lowercased() == "100-continue" {
                context.writeAndFlush(
                    wrapOutboundOut(.head(HTTPResponseHead(version: request.version, status: .continue))),
                    promise: nil)
            }
        case .body(var buffer):
            guard case .reading = phase else { return }
            guard body.count + buffer.readableBytes <= limits.body else {
                refuse(HTTPAnswer(status: 413), context: context)
                return
            }
            body += buffer.readBytes(length: buffer.readableBytes) ?? []
        case .end:
            guard case .reading(let head, let keepAlive) = phase else { return }
            deadline?.cancel()
            phase = .serving
            requests += 1
            serve(head, number: requests, keepAlive: keepAlive, body: Data(body), context: context)
            body = []
        }
    }

    // Nothing more of the request is read: the connection closes after the answer.
    private func refuse(_ answer: HTTPAnswer, context: ChannelHandlerContext) {
        deadline?.cancel()
        phase = .refused
        body = []
        Self.write(answer, on: context.channel, keepAlive: false)
    }

    // The next request's head, or this one's body, must come within `limit`.
    private func expect(_ limit: Duration, on channel: any Channel) {
        deadline?.cancel()
        let bound = NIOLoopBound(self, eventLoop: channel.eventLoop)
        deadline = channel.eventLoop.scheduleTask(in: RemoteHTTPServer.timeAmount(limit)) {
            bound.value.missed(channel)
        }
    }

    private func missed(_ channel: any Channel) {
        switch phase {
        case .waiting:
            channel.close(promise: nil)
        case .reading:
            phase = .refused
            body = []
            Self.write(HTTPAnswer(status: 408), on: channel, keepAlive: false)
        case .refused, .serving:
            break
        }
    }

    private func serve(_ head: HTTPHead, number: Int, keepAlive: Bool, body: Data, context: ChannelHandlerContext) {
        let (channel, endpoint, peer, limits) = (context.channel, endpoint, peer, limits)
        let bound = NIOLoopBound(self, eventLoop: context.eventLoop)
        Task {
            switch await endpoint.respond(to: head, body: body, peer: peer) {
            case .answer(let answer):
                Self.write(answer, on: channel, keepAlive: keepAlive)
            case .stream(let reply):
                let open = try? await channel.eventLoop.submit {
                    bound.value.reply = reply
                    return bound.value.isOpen
                }.get()
                if open == true {
                    await Self.write(reply, on: channel, keepAlive: keepAlive, every: limits.keepAlive)
                } else {
                    reply.clientClosed()
                }
            }
            channel.eventLoop.execute {
                bound.value.served(number, on: channel, keepAlive: keepAlive)
            }
        }
    }

    private func served(_ number: Int, on channel: any Channel, keepAlive: Bool) {
        guard number == requests, case .serving = phase else { return }
        reply = nil
        guard keepAlive, isOpen else { return }
        phase = .waiting
        expect(limits.idle, on: channel)
    }

    func channelInactive(context: ChannelHandlerContext) {
        isOpen = false
        deadline?.cancel()
        reply?.clientClosed()
        reply = nil
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        // A WebSocket the endpoint didn't take: the request comes next, and its answer says why.
        guard error as? NIOWebSocketUpgradeError != NIOWebSocketUpgradeError.unsupportedWebSocketTarget else { return }
        context.close(promise: nil)
    }

    static func write(_ answer: HTTPAnswer, on channel: any Channel, keepAlive: Bool) {
        var headers = HTTPHeaders(answer.fields.map { ($0.name, $0.value) })
        headers.replaceOrAdd(name: "Content-Length", value: String(answer.body.count))
        if !keepAlive {
            headers.replaceOrAdd(name: "Connection", value: "close")
        }
        let head = HTTPResponseHead(
            version: .http1_1, status: HTTPResponseStatus(statusCode: answer.status), headers: headers)
        channel.write(HTTPServerResponsePart.head(head), promise: nil)
        if !answer.body.isEmpty {
            channel.write(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: answer.body))), promise: nil)
        }
        let written = channel.writeAndFlush(HTTPServerResponsePart.end(nil))
        if !keepAlive {
            written.whenComplete { _ in channel.close(promise: nil) }
        }
    }

    // 503 when the parts end before anything was written.
    static func write(_ reply: HTTPReplyStream, on channel: any Channel, keepAlive: Bool, every interval: Duration)
        async
    {
        var beats: Task<Void, Never>?
        defer { beats?.cancel() }
        for await part in reply.parts {
            switch part {
            case .answer(let answer):
                write(answer, on: channel, keepAlive: keepAlive)
                return
            case .begin(let fields):
                guard beats == nil else { continue }
                let headers = HTTPHeaders(fields.map { ($0.name, $0.value) })
                channel.writeAndFlush(
                    HTTPServerResponsePart.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers)),
                    promise: nil)
                let heartbeat = reply.heartbeat
                beats = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: interval)
                        guard !Task.isCancelled else { return }
                        channel.writeAndFlush(
                            HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: heartbeat))), promise: nil)
                    }
                }
            case .body(let data):
                guard beats != nil else { continue }
                channel.writeAndFlush(HTTPServerResponsePart.body(.byteBuffer(ByteBuffer(bytes: data))), promise: nil)
            }
        }
        guard beats != nil else {
            write(HTTPAnswer(status: 503), on: channel, keepAlive: keepAlive)
            return
        }
        beats?.cancel()
        end(on: channel, keepAlive: keepAlive)
    }

    private static func end(on channel: any Channel, keepAlive: Bool) {
        let written = channel.writeAndFlush(HTTPServerResponsePart.end(nil))
        if !keepAlive {
            written.whenComplete { _ in channel.close(promise: nil) }
        }
    }
}
