import Foundation
import OSMatesDomain

// The viewing Mac's decoder of a window's views, one after another: one hand-over at a time, in order (ADR-0174
// point 11).
public protocol FrameDecoding: Sendable {
    // Suspends until the decoder admits the frame, under the format of the `stream` in force when it arrived, or a
    // flush cancels it.
    func admit(_ frame: ViewFrame, format: ViewStreamFormat) async -> FrameAdmission
    // Cancels a hand-over under way and drops what the decoder holds.
    func flush() async
    // What the decoder says from now on of frames it admitted; a later call's stream ends the one before.
    func trouble() async -> AsyncStream<DecoderTrouble>
}

public enum FrameAdmission: Hashable, Sendable {
    case admitted
    // Admitted, but the decoder lost some of it: the next key frame mends the picture.
    case admittedWithDecodeFailures
    // A flush took it before the decoder did.
    case flushed
    // The decoder takes nothing more until a flush.
    case needsFlush
}

public enum DecoderTrouble: Hashable, Sendable {
    case decodeFailed
    case needsFlush
}
