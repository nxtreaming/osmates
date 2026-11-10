import Foundation
import OSMatesDomain

// A view's frames on the viewing Mac. Each goes to the decoder in order, one at a time, and is acknowledged only once the
// decoder admitted it, so the worker's 2 frames in flight bound what waits here. A third unacknowledged frame breaks
// the view's protocol. A flush acknowledges what it took as dropped and asks for a key frame, and the frames before
// one go as dropped without reaching the decoder (ADR-0174 point 11).
public actor ViewReceiver {
    public static let maximumUnacknowledged = 2

    // The newest frame the decoder admitted, which the viewer's points are made on.
    public typealias Shown = @Sendable (ViewFrame) -> Void

    private struct Waiting {
        var frame: ViewFrame
        var format: ViewStreamFormat
    }

    private let decoder: any FrameDecoding
    private let send: @Sendable (ViewMessage) -> Void
    private let shown: Shown
    private var format: ViewStreamFormat?
    private var waiting: [Waiting] = []
    private var handingOver = false
    private var pumping = false
    private var awaitsKeyFrame = false
    private var isEnded = false
    private var pump: Task<Void, Never>?
    private var listening: Task<Void, Never>?

    public init(
        decoder: any FrameDecoding, send: @escaping @Sendable (ViewMessage) -> Void,
        shown: @escaping Shown = { _ in }
    ) {
        self.decoder = decoder
        self.send = send
        self.shown = shown
    }

    // A `stream` or a `frame` from the worker; false when it breaks the view's protocol.
    public func take(_ message: ViewMessage) -> Bool {
        guard !isEnded else { return true }
        listen()
        switch message {
        case .stream(let format):
            self.format = format
            return true
        case .frame(let frame):
            guard let format, unacknowledged < Self.maximumUnacknowledged else { return false }
            waiting.append(Waiting(frame: frame, format: format))
            startPump()
            return true
        default:
            return true
        }
    }

    public var unacknowledged: Int { waiting.count + (handingOver ? 1 : 0) }

    // Nothing more is handed over or acknowledged.
    public func end() async {
        guard !isEnded else { return }
        isEnded = true
        waiting = []
        pump?.cancel()
        listening?.cancel()
        await decoder.flush()
    }

    private func listen() {
        guard listening == nil else { return }
        let decoder = decoder
        listening = Task { [weak self] in
            for await event in await decoder.trouble() {
                await self?.troubled(event)
            }
        }
    }

    private func startPump() {
        guard !pumping, !isEnded else { return }
        pumping = true
        pump = Task { [weak self] in await self?.handOver() }
    }

    private func handOver() async {
        defer { pumping = false }
        while !isEnded, !waiting.isEmpty {
            let next = waiting.removeFirst()
            if awaitsKeyFrame, !next.frame.isKeyFrame {
                send(.ack(sequence: next.frame.sequence, dropped: true))
                continue
            }
            awaitsKeyFrame = false
            handingOver = true
            let admission = await decoder.admit(next.frame, format: next.format)
            handingOver = false
            guard !isEnded else { return }
            switch admission {
            case .admitted:
                send(.ack(sequence: next.frame.sequence, dropped: false))
                shown(next.frame)
            case .admittedWithDecodeFailures:
                send(.ack(sequence: next.frame.sequence, dropped: false))
                shown(next.frame)
                send(.keyFrame)
            case .flushed:
                send(.ack(sequence: next.frame.sequence, dropped: true))
            case .needsFlush:
                send(.ack(sequence: next.frame.sequence, dropped: true))
                await flush()
            }
        }
    }

    private func troubled(_ event: DecoderTrouble) async {
        guard !isEnded else { return }
        switch event {
        case .decodeFailed:
            send(.keyFrame)
        case .needsFlush:
            await flush()
        }
    }

    // A frame being handed over comes back flushed, and the hand-over acknowledges it and those waiting as dropped.
    private func flush() async {
        guard !awaitsKeyFrame else { return }
        awaitsKeyFrame = true
        send(.keyFrame)
        await decoder.flush()
        startPump()
    }
}
