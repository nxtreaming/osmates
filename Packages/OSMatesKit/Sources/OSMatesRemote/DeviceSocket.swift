import Foundation
import NIOCore
import NIOWebSocket
import OSMatesDomain
import Synchronization

// The text frames of a device connection, either end: what the routes read and write, without NIO (ADR-0151).
public protocol DeviceChannel: Sendable {
    // Ends when the connection closes.
    var frames: AsyncStream<Data> { get }
    func send(_ frame: Data) async
    // Nil closes it as done (1000); a refusal closes it with why. The other end's close is waited for `waiting`.
    func close(_ refusal: DeviceRefusal?, waiting: Duration) async
    // Closes it now as going away (1001): the other end keeps what the connection carried, as for a cut.
    func leave() async
    // Once `frames` ended: the other end closed it as done, rather than the connection being cut or refused.
    var endedNormally: Bool { get }
}

extension DeviceChannel {
    public func close(_ refusal: DeviceRefusal?) async {
        await close(refusal, waiting: .seconds(5))
    }
}

// RFC 6455 close codes, and 4000 for a refusal of the device protocol's.
enum DeviceClose {
    static let normal: UInt16 = 1000
    static let goingAway: UInt16 = 1001
    static let protocolError: UInt16 = 1002
    static let refused: UInt16 = 4000
}

// Bytes of frames the reader has not taken: past the limit the connection reads no more until it catches up.
final class Backlog: Sendable {
    private let limit: Int
    private let state = Mutex((bytes: 0, paused: false))

    init(limit: Int) {
        self.limit = limit
    }

    var hasRoom: Bool {
        state.withLock { state in
            state.paused = state.bytes >= limit
            return !state.paused
        }
    }

    func added(_ count: Int) {
        state.withLock { $0.bytes += count }
    }

    // True when reading waited for this.
    func taken(_ count: Int) -> Bool {
        state.withLock { state in
            state.bytes -= count
            guard state.paused, state.bytes < limit else { return false }
            state.paused = false
            return true
        }
    }
}

// One reader's iterator, which the stream it feeds calls from the reading task alone.
private final class FrameIterator: @unchecked Sendable {
    private var iterator: AsyncStream<Data>.AsyncIterator

    init(_ stream: AsyncStream<Data>) {
        iterator = stream.makeAsyncIterator()
    }

    func next() async -> Data? {
        await iterator.next()
    }
}

// Reads only while the frames waiting for the route are under `limit` bytes.
final class DeviceSocket: DeviceChannel, Sendable {
    let frames: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let channel: any Channel
    // A client masks what it sends (RFC 6455 5.3).
    private let masks: Bool
    let backlog: Backlog
    private let state = Mutex<(sentClose: Bool, closeCode: UInt16?)>((false, nil))

    init(channel: any Channel, masks: Bool, limit: Int) {
        self.channel = channel
        self.masks = masks
        let backlog = Backlog(limit: limit)
        self.backlog = backlog
        let (queued, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
        self.continuation = continuation
        let iterator = FrameIterator(queued)
        frames = AsyncStream(unfolding: {
            guard let frame = await iterator.next() else { return nil }
            if backlog.taken(frame.count) {
                channel.read()
            }
            return frame
        })
    }

    var endedNormally: Bool { state.withLock { $0.closeCode == DeviceClose.normal } }

    func send(_ frame: Data) async {
        guard !state.withLock({ $0.sentClose }) else { return }
        let buffer = channel.allocator.buffer(bytes: frame)
        let message = WebSocketFrame(fin: true, opcode: .text, maskKey: masks ? .random() : nil, data: buffer)
        try? await channel.writeAndFlush(message).get()
    }

    func close(_ refusal: DeviceRefusal?, waiting: Duration) async {
        guard
            let answering = await sendClose(
                refusal == nil ? DeviceClose.normal : DeviceClose.refused, reason: refusal?.message)
        else { return }
        // Answers the other end's close; otherwise its close answers this one after its last answers.
        let channel = channel
        guard !answering else {
            try? await channel.close()
            return
        }
        channel.eventLoop.scheduleTask(in: RemoteHTTPServer.timeAmount(waiting)) { channel.close(promise: nil) }
    }

    // Goes at once, even after a close sent as done.
    func leave() async {
        _ = await sendClose(DeviceClose.goingAway, reason: nil)
        try? await channel.close()
    }

    // Nil when a close went before; else whether the other end's came first.
    private func sendClose(_ code: UInt16, reason: String?) async -> Bool? {
        let (first, answering) = state.withLock { state in
            defer { state.sentClose = true }
            return (!state.sentClose, state.closeCode != nil)
        }
        guard first else { return nil }
        var buffer = channel.allocator.buffer(capacity: 125)
        buffer.write(webSocketErrorCode: WebSocketErrorCode(codeNumber: Int(code)))
        if let reason {
            buffer.writeString(String(reason.utf8.prefix(120)) ?? "")
        }
        let frame = WebSocketFrame(fin: true, opcode: .connectionClose, maskKey: masks ? .random() : nil, data: buffer)
        try? await channel.writeAndFlush(frame).get()
        return answering
    }

    fileprivate func received(_ frame: WebSocketFrame) {
        switch frame.opcode {
        case .text:
            var data = frame.unmaskedData
            let bytes = Data(data.readBytes(length: data.readableBytes) ?? [])
            backlog.added(bytes.count)
            continuation.yield(bytes)
        case .ping:
            let pong = WebSocketFrame(
                fin: true, opcode: .pong, maskKey: masks ? .random() : nil, data: frame.unmaskedData)
            channel.writeAndFlush(pong, promise: nil)
        // The route answers a close once it is done, its last answers first (RFC 6455 5.5.1 lets it finish them).
        case .connectionClose:
            var data = frame.unmaskedData
            let code = data.readInteger(as: UInt16.self)
            let answered = state.withLock { state in
                state.closeCode = code ?? DeviceClose.normal
                return state.sentClose
            }
            continuation.finish()
            if answered {
                channel.close(promise: nil)
            }
        case .binary:
            // The device protocol is text only.
            continuation.finish()
            channel.close(promise: nil)
        default:
            break
        }
    }

    fileprivate func ended() {
        continuation.finish()
    }
}

// With autoRead off, it asks for more only while the route keeps up.
final class DeviceSocketHandler: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame

    private let socket: DeviceSocket

    init(socket: DeviceSocket) {
        self.socket = socket
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        socket.received(unwrapInboundIn(data))
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        if socket.backlog.hasRoom {
            context.read()
        }
        context.fireChannelReadComplete()
    }

    func channelInactive(context: ChannelHandlerContext) {
        socket.ended()
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        socket.ended()
        context.close(promise: nil)
    }
}

// RFC 6455 5.1 to 5.3, before fragments are joined and drop these bits; a breach closes with 1002.
final class WebSocketFrameCheck: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = WebSocketFrame
    typealias InboundOut = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    // The server reads a client's frames, which are masked.
    private let readsMasked: Bool
    private var failed = false

    init(readsMasked: Bool) {
        self.readsMasked = readsMasked
    }

    static let opcodes: [WebSocketOpcode] = [.continuation, .text, .binary, .connectionClose, .ping, .pong]

    static func allows(_ frame: WebSocketFrame, masked: Bool) -> Bool {
        (frame.maskKey != nil) == masked && !frame.rsv1 && !frame.rsv2 && !frame.rsv3
            && opcodes.contains(frame.opcode)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !failed else { return }
        let frame = unwrapInboundIn(data)
        guard Self.allows(frame, masked: readsMasked) else {
            failed = true
            var buffer = context.channel.allocator.buffer(capacity: 2)
            buffer.write(webSocketErrorCode: WebSocketErrorCode(codeNumber: Int(DeviceClose.protocolError)))
            let close = WebSocketFrame(
                fin: true, opcode: .connectionClose, maskKey: readsMasked ? nil : .random(), data: buffer)
            let channel = context.channel
            context.writeAndFlush(wrapOutboundOut(close)).whenComplete { _ in channel.close(promise: nil) }
            return
        }
        context.fireChannelRead(data)
    }
}

extension DeviceSocket {
    static func install(
        on channel: any Channel, masks: Bool, backlog limit: Int = DeviceProtocol.maximumLine
    ) throws -> DeviceSocket {
        let socket = DeviceSocket(channel: channel, masks: masks, limit: limit)
        let pipeline = channel.pipeline.syncOperations
        try pipeline.addHandler(WebSocketFrameCheck(readsMasked: !masks))
        try pipeline.addHandler(
            NIOWebSocketFrameAggregator(
                minNonFinalFragmentSize: 0, maxAccumulatedFrameCount: 1 << 12,
                maxAccumulatedFrameSize: DeviceProtocol.maximumLine))
        try pipeline.addHandler(DeviceSocketHandler(socket: socket))
        try channel.syncOptions?.setOption(ChannelOptions.autoRead, value: false)
        channel.read()
        return socket
    }
}
