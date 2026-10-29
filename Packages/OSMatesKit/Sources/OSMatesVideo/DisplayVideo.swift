import CoreGraphics
import Foundation
import OSMatesApplication
import OSMatesDomain

// A display's frames into an HEVCVideoWriter: while it is not held, a look every 1/5 s, and a frame only when the
// display's frame number changed, timed as it came (ADR-0101 point 13). Held, it looks at nothing.
public actor DisplayVideo: VideoRecording {
    // The display's newest picture when its frame number is not `after`; nil otherwise, or when there is none.
    public typealias Frames = @Sendable (_ after: UInt64?) async -> (image: CGImage, frame: UInt64)?

    private let writer: HEVCVideoWriter
    private let frames: Frames
    private let interval: Duration
    private let began = ContinuousClock.now
    private var held = true
    private var looking: Task<Void, Never>?
    private var lastFrame: UInt64?
    // The end of the last time it was not held, which the movie lasts to.
    private var activeUntil: Duration?
    private var finishing: Task<VideoSummary, Never>?

    public init(
        file: URL, width: Int, height: Int, limits: VideoLimits, frames: @escaping Frames,
        hasHardwareEncoder: () -> Bool = HEVCVideoWriter.hasHardwareEncoder
    ) throws {
        writer = try HEVCVideoWriter(
            url: file, width: width, height: height, maxBytes: limits.maxBytes,
            framesPerSecond: limits.framesPerSecond, hasHardwareEncoder: hasHardwareEncoder)
        self.frames = frames
        interval = .seconds(1) / max(limits.framesPerSecond, 1)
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
        let (writer, until) = (writer, activeUntil)
        let finishing = Task { await writer.finish(end, until: until) }
        self.finishing = finishing
        return await finishing.value
    }

    private func look() async {
        while !Task.isCancelled, !held, finishing == nil {
            let started = ContinuousClock.now
            activeUntil = started - began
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
            try? await Task.sleep(until: started + interval)
        }
    }
}
