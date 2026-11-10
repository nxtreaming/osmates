import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The viewing Mac's decoder as tests drive it: each hand-over waits until the test lets it go with an admission, and a
// flush lets the one under way go as flushed.
public final class FakeFrameDecoder: FrameDecoding, Sendable {
    private struct State {
        var handedOver: [(ViewFrame, ViewStreamFormat)] = []
        var pending: CheckedContinuation<FrameAdmission, Never>?
        // Admissions given before their hand-over came, in order.
        var answers: [FrameAdmission] = []
        var flushes = 0
    }

    // A report before the receiver listens waits for it.
    private let troubles = Mutex(
        (continuation: AsyncStream<DecoderTrouble>.Continuation?.none, early: [DecoderTrouble]()))
    private let state = Mutex(State())

    // `admitting`: each hand-over is admitted at once, as a decoder that keeps up does.
    public init(admitting: Bool = false) {
        self.admitsAtOnce = admitting
    }

    public func trouble() async -> AsyncStream<DecoderTrouble> {
        let (stream, continuation) = AsyncStream.makeStream(of: DecoderTrouble.self)
        troubles.withLock { troubles in
            troubles.continuation?.finish()
            troubles.continuation = continuation
            for event in troubles.early {
                continuation.yield(event)
            }
            troubles.early = []
        }
        return stream
    }

    private let admitsAtOnce: Bool

    public func admit(_ frame: ViewFrame, format: ViewStreamFormat) async -> FrameAdmission {
        await withCheckedContinuation { continuation in
            let ready = state.withLock { state -> FrameAdmission? in
                state.handedOver.append((frame, format))
                if admitsAtOnce { return .admitted }
                if !state.answers.isEmpty { return state.answers.removeFirst() }
                state.pending = continuation
                return nil
            }
            if let ready {
                continuation.resume(returning: ready)
            }
        }
    }

    public func flush() async {
        let pending = state.withLock { state in
            state.flushes += 1
            defer { state.pending = nil }
            return state.pending
        }
        pending?.resume(returning: .flushed)
    }

    // The hand-over under way ends with `admission`, or the next one does at once.
    public func answer(_ admission: FrameAdmission = .admitted) {
        let pending = state.withLock { state in
            guard let pending = state.pending else {
                state.answers.append(admission)
                return CheckedContinuation<FrameAdmission, Never>?.none
            }
            state.pending = nil
            return pending
        }
        pending?.resume(returning: admission)
    }

    public func report(_ event: DecoderTrouble) {
        troubles.withLock { troubles in
            if let continuation = troubles.continuation {
                continuation.yield(event)
            } else {
                troubles.early.append(event)
            }
        }
    }

    public var handedOver: [(frame: ViewFrame, format: ViewStreamFormat)] {
        state.withLock { $0.handedOver.map { (frame: $0.0, format: $0.1) } }
    }

    public var isHandingOver: Bool { state.withLock { $0.pending != nil } }
    public var flushes: Int { state.withLock { $0.flushes } }
}

extension FakeViewChannel {
    // The worker's message as the viewer's channel reads it.
    public func workerSends(_ message: ViewMessage) {
        viewerSends(message)
    }

    // Every whole message the viewer wrote, in order.
    public var writtenToWorker: [ViewMessage] { written(.toWorker) }
}
