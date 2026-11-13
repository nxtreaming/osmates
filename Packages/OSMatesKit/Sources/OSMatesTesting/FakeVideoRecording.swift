import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A recording's video that keeps its holds, counts a frame for each time it was let go and ends once (ADR-0101 point
// 13).
public final class FakeVideoRecording: VideoRecording, Sendable {
    private struct State {
        var holds: [Bool] = []
        var ends: [VideoEnd] = []
        var ownEnd: VideoEnd?
        var summary: VideoSummary?
        var stallsFinish = false
        var notes: [(input: TrajectoryInput, seq: UInt64?)] = []
    }

    public let file: URL
    public let limits: VideoLimits
    private let state = Mutex(State())

    public init(file: URL, limits: VideoLimits) {
        self.file = file
        self.limits = limits
    }

    public var holds: [Bool] {
        state.withLock { $0.holds }
    }

    // True from its start until the first word.
    public var isHeld: Bool {
        state.withLock { $0.holds.last ?? true }
    }

    public var ends: [VideoEnd] {
        state.withLock { $0.ends }
    }

    // As the writer ends by itself at its budget or a failure.
    public func endByItself(_ end: VideoEnd) {
        state.withLock { $0.ownEnd = end }
    }

    // Finishes wait until let go, as a writer whose last fragment never lands.
    public func stallFinish(_ stalls: Bool) {
        state.withLock { $0.stallsFinish = stalls }
    }

    public var notes: [(input: TrajectoryInput, seq: UInt64?)] {
        state.withLock { $0.notes }
    }

    public func note(
        _ input: TrajectoryInput, seq: UInt64?, from start: ContinuousClock.Instant, to end: ContinuousClock.Instant
    ) async {
        guard limits.keepsInputs else { return }
        state.withLock { $0.notes.append((input, seq)) }
    }

    public func hold(_ held: Bool) async {
        state.withLock { $0.holds.append(held) }
    }

    public func finish(_ end: VideoEnd) async -> VideoSummary {
        while state.withLock({ $0.stallsFinish }) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return state.withLock { state in
            state.ends.append(end)
            if let summary = state.summary { return summary }
            let frames = state.holds.filter { !$0 }.count
            let summary = VideoSummary(
                bytes: frames == 0 ? 0 : 1000, frames: frames, duration: Double(frames), width: 1280, height: 800,
                end: state.ownEnd ?? end, problem: state.ownEnd == .failed ? "the encoder failed" : nil)
            state.summary = summary
            return summary
        }
    }
}
