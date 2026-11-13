import Foundation

// What a recording's video may take, which osmatesd hands the worker that writes it (ADR-0101 point 13).
public struct VideoLimits: Codable, Hashable, Sendable {
    // The recording's video budget that is left.
    public var maxBytes: UInt64
    public var framesPerSecond: Int
    // The worker ends the video while its volume has less free.
    public var freeRoom: UInt64
    // A trajectory recording's: the worker times each input of the video's session on it (ADR-0203).
    public var keepsInputs: Bool

    public init(
        maxBytes: UInt64, framesPerSecond: Int = 5, freeRoom: UInt64 = HostRoom.toRun, keepsInputs: Bool = false
    ) {
        self.maxBytes = maxBytes
        self.framesPerSecond = framesPerSecond
        self.freeRoom = freeRoom
        self.keepsInputs = keepsInputs
    }
}

public enum VideoEnd: String, Codable, Hashable, Sendable, CaseIterable {
    // osmatesd ended it, with its recording or its setting.
    case closed
    case machineStopped
    // The worker lost osmatesd, whose next start closes the recording.
    case osmatesdLost
    // It reached the recording's video budget.
    case capped
    case lowRoom
    case failed
}

public struct VideoSummary: Codable, Hashable, Sendable {
    public var bytes: UInt64
    public var frames: Int
    // Frames the encoder was not ready for.
    public var dropped: Int
    // From the first frame to the end of the last time the agent held the machine.
    public var duration: Double
    public var width: Int
    public var height: Int
    public var end: VideoEnd
    // Why a failed video failed.
    public var problem: String?
    // When its first frame was taken, its time 0, RFC 3339 in UTC with milliseconds; nil without a frame.
    public var began: String?
    // With `keepsInputs`, the session's inputs on its timeline, and those past `VideoTimeline.maximumInputs`.
    public var inputs: [TimedInput]?
    public var inputsDropped: Int?

    public init(
        bytes: UInt64, frames: Int, dropped: Int = 0, duration: Double, width: Int, height: Int, end: VideoEnd,
        problem: String? = nil, began: String? = nil, inputs: [TimedInput]? = nil, inputsDropped: Int? = nil
    ) {
        self.began = began
        self.inputs = inputs
        self.inputsDropped = inputsDropped
        self.bytes = bytes
        self.frames = frames
        self.dropped = dropped
        self.duration = duration
        self.width = width
        self.height = height
        self.end = end
        self.problem = problem
    }
}
