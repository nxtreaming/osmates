import CoreGraphics
import Foundation
import OSMatesApplication
import OSMatesDomain

// A display's frames into an HEVCVideoWriter: while it is not held, a look every 1/5 s, and a frame only when the
// display's frame changed, timed as it came (ADR-0101 point 13). Held, it looks at nothing.
public actor DisplayVideo: VideoRecording {
    // The display's newest picture when its frame is not `after`; nil otherwise, or when there is none.
    public typealias Frames = @Sendable (_ after: FrameID?) async -> (image: CGImage, frame: FrameID)?

    private let writer: HEVCVideoWriter
    private let frames: Frames
    private let interval: Duration
    // Time since the video was made on the clock its looks are paced on, which tests move.
    private let elapsed: @Sendable () -> Duration
    private let sleepUntil: @Sendable (Duration) async throws -> Void
    private let began = ContinuousClock.now
    // The Mac's clock as `began` was read, which the inputs' times are given on.
    private let beganAt = Date.now
    private let keepsInputs: Bool
    private var marks: [VideoTimeline.Mark] = []
    private var marksDropped = 0
    private var held = true
    private var looking: Task<Void, Never>?
    private var lastFrame: FrameID?
    // The end of the last time it was not held, which the movie lasts to.
    private var activeUntil: Duration?
    private var finishing: Task<VideoSummary, Never>?

    public init<C: Clock<Duration>>(
        file: URL, width: Int, height: Int, limits: VideoLimits, frames: @escaping Frames,
        clock: C = ContinuousClock(), hasHardwareEncoder: () -> Bool = HEVCVideoWriter.hasHardwareEncoder
    ) throws {
        writer = try HEVCVideoWriter(
            url: file, width: width, height: height, maxBytes: limits.maxBytes,
            framesPerSecond: limits.framesPerSecond, hasHardwareEncoder: hasHardwareEncoder)
        self.frames = frames
        interval = .seconds(1) / max(limits.framesPerSecond, 1)
        keepsInputs = limits.keepsInputs
        let start = clock.now
        elapsed = { start.duration(to: clock.now) }
        sleepUntil = { try await clock.sleep(until: start.advanced(by: $0), tolerance: nil) }
    }

    // On the clock that times the frames, so that an input's time on the movie is its distance from the first frame.
    public func note(
        _ input: TrajectoryInput, seq: UInt64?, from start: ContinuousClock.Instant, to end: ContinuousClock.Instant
    ) {
        guard keepsInputs, finishing == nil else { return }
        guard marks.count < VideoTimeline.maximumInputs else {
            marksDropped += 1
            return
        }
        marks.append(VideoTimeline.Mark(input: input, seq: seq, start: start - began, end: end - began))
    }

    public func hold(_ held: Bool) {
        guard finishing == nil, held != self.held else { return }
        self.held = held
        if held {
            looking?.cancel()
            looking = nil
            activeUntil = ContinuousClock.now - began
        } else {
            // A display stream that stopped while held starts again without counting a frame.
            lastFrame = nil
            looking = Task { await self.look() }
        }
    }

    public func finish(_ end: VideoEnd) async -> VideoSummary {
        if let finishing {
            return await finishing.value
        }
        if !held {
            activeUntil = ContinuousClock.now - began
        }
        held = true
        looking?.cancel()
        looking = nil
        // A look still waiting for its frame finds the writer finished.
        let (writer, until, beganAt) = (writer, activeUntil, beganAt)
        let (marks, dropped, keepsInputs) = (marks, marksDropped, keepsInputs)
        let finishing = Task {
            var summary = await writer.finish(end, until: until)
            let first = writer.firstFrame
            summary.began = VideoTimeline.firstFrame(began: beganAt, first: first)
            if keepsInputs {
                summary.inputs = VideoTimeline.timed(marks, first: first, began: beganAt)
                summary.inputsDropped = dropped > 0 ? dropped : nil
            }
            return summary
        }
        self.finishing = finishing
        return await finishing.value
    }

    private func look() async {
        while !Task.isCancelled, !held, finishing == nil {
            let looked = elapsed()
            activeUntil = ContinuousClock.now - began
            if let next = await frames(lastFrame), !Task.isCancelled, !held, finishing == nil,
                writer.append(next.image, at: ContinuousClock.now - began)
            {
                lastFrame = next.frame
            }
            // At its budget or on a failed encoder, it ends by itself, so that its last fragment is written.
            if let end = writer.end {
                _ = await finish(end)
                return
            }
            try? await sleepUntil(looked + interval)
        }
    }
}
