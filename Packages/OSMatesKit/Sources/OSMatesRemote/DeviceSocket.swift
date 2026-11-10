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
    // A view's message, as one binary frame, which goes without waiting for the frames before it (ADR-0174).
    func send(binary frame: Data) async
    // Returns once what waits to be written is under the connection's high water mark.
    func waitUntilWritable() async
    // A text frame, after which the close an unpairing makes sends `last` first, as a view's opening and its
    // `ended(notAllowed)` (ADR-0174).
    func send(_ frame: Data, thenOnUnpairing last: Data) async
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

// How a route's frames go: text only, or on `/v1/view` binary after at most `textFirst` text frames (ADR-0174).
enum DeviceFraming: Sendable, Equatable {
    case text
    case binary(textFirst: Int)
}

// Reads only while the frames waiting for the route are under `limit` bytes.
final class DeviceSocket: DeviceChannel, Sendable {
    // A view's writes wait past 9 MiB, two frames at the cap and the small messages (ADR-0174 point 1).
    static let viewWaterMarks = ChannelOptions.Types.WriteBufferWaterMark(low: 1 << 20, high: 9 << 20)

    let frames: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let channel: any Channel
    // A client masks what it sends (RFC 6455 5.3).
    private let masks: Bool
    let backlog: Backlog
    private let state = Mutex<(sentClose: Bool, closeCode: UInt16?, unpairing: Data?, unpaired: Bool)>(
        (false, nil, nil, false))
    private let framing: Mutex<DeviceFraming>
    private let writable = Mutex<(isWritable: Bool, waiting: [CheckedContinuation<Void, Never>])>((true, []))

    init(channel: any Channel, masks: Bool, limit: Int, framing: DeviceFraming = .text) {
        self.channel = channel
        self.masks = masks
        self.framing = Mutex(framing)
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
        try? await channel.writeAndFlush(text(frame)).get()
    }

    // One step with the close: an unpairing either closes before the frame goes, or sends `last` after it.
    func send(_ frame: Data, thenOnUnpairing last: Data) async {
        let written = state.withLock { state -> EventLoopFuture<Void>? in
            guard !state.sentClose else { return nil }
            state.unpairing = last
            return channel.writeAndFlush(text(frame))
        }
        try? await written?.get()
    }

    private func text(_ frame: Data) -> WebSocketFrame {
        WebSocketFrame(
            fin: true, opcode: .text, maskKey: masks ? .random() : nil, data: channel.allocator.buffer(bytes: frame))
    }

    func send(binary frame: Data) async {
        guard !state.withLock({ $0.sentClose }) else { return }
        write(binary: frame)
    }

    private func write(binary frame: Data, promise: EventLoopPromise<Void>? = nil) {
        let buffer = channel.allocator.buffer(bytes: frame)
        let message = WebSocketFrame(fin: true, opcode: .binary, maskKey: masks ? .random() : nil, data: buffer)
        channel.writeAndFlush(message, promise: promise)
    }

    // The listener's end of a Mac no longer paired: nothing more it sends reaches the route, and nothing the route
    // sends after now goes. The route's last frame goes first; a cancel drops what the stack hasn't taken, so the close
    // waits for it, at most a second.
    func closeUnpaired() {
        let last = state.withLock { state -> Data? in
            defer {
                state.sentClose = true
                state.unpaired = true
            }
            return state.sentClose ? nil : state.unpairing
        }
        let channel = channel
        guard let last else { return channel.close(promise: nil) }
        let written = channel.eventLoop.makePromise(of: Void.self)
        write(binary: last, promise: written)
        written.futureResult.whenComplete { _ in channel.close(promise: nil) }
        channel.eventLoop.scheduleTask(in: .seconds(1)) { channel.close(promise: nil) }
    }

    func waitUntilWritable() async {
        await withCheckedContinuation { continuation in
            let ready = writable.withLock { state -> Bool in
                guard !state.isWritable, channel.isActive else { return true }
                state.waiting.append(continuation)
                return false
            }
            if ready {
                continuation.resume()
            }
        }
    }

    fileprivate func writabilityChanged(_ isWritable: Bool) {
        let waiting = writable.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.isWritable = isWritable
            guard isWritable else { return [] }
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting {
            continuation.resume()
        }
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
        guard !state.withLock({ $0.unpaired }) else { return }
        switch frame.opcode {
        case .text:
            let takes = framing.withLock { framing -> Bool in
                switch framing {
                case .text: return true
                case .binary(let textFirst):
                    guard textFirst > 0 else { return false }
                    framing = .binary(textFirst: textFirst - 1)
                    return true
                }
            }
            guard takes else {
                continuation.finish()
                channel.close(promise: nil)
                return
            }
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
            // Only a view's messages are binary, after its opening.
            guard case .binary = framing.withLock({ $0 }) else {
                continuation.finish()
                channel.close(promise: nil)
                return
            }
            framing.withLock { $0 = .binary(textFirst: 0) }
            var data = frame.unmaskedData
            let bytes = Data(data.readBytes(length: data.readableBytes) ?? [])
            backlog.added(bytes.count)
            continuation.yield(bytes)
        default:
            break
        }
    }

    fileprivate func ended() {
        continuation.finish()
        writabilityChanged(true)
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

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        socket.writabilityChanged(context.channel.isWritable)
        context.fireChannelWritabilityChanged()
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
    // A message is at most `limit` bytes however it was fragmented, and reading waits past as many unread.
    static func install(
        on channel: any Channel, masks: Bool, backlog limit: Int = DeviceProtocol.maximumLine,
        framing: DeviceFraming = .text
    ) throws -> DeviceSocket {
        let socket = DeviceSocket(channel: channel, masks: masks, limit: limit, framing: framing)
        if case .binary = framing {
            try channel.syncOptions?.setOption(ChannelOptions.writeBufferWaterMark, value: viewWaterMarks)
        }
        let pipeline = channel.pipeline.syncOperations
        try pipeline.addHandler(WebSocketFrameCheck(readsMasked: !masks))
        try pipeline.addHandler(
            NIOWebSocketFrameAggregator(
                minNonFinalFragmentSize: 0, maxAccumulatedFrameCount: 1 << 12, maxAccumulatedFrameSize: limit))
        try pipeline.addHandler(DeviceSocketHandler(socket: socket))
        try channel.syncOptions?.setOption(ChannelOptions.autoRead, value: false)
        channel.read()
        return socket
    }
}
