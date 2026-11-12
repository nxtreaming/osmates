import Foundation

// A Linux machine's display drawn by the app's virgl GPU in place of its engine's 2D one (ADR-0157, ADR-0193).
public enum AcceleratedGraphics {
    // Why a run with the GPU saves no memory, for a suspend's and a snapshot's refusal.
    public static let memoryNotSaved =
        "3D acceleration is on, and the GPU's state is not saved; turn 3D acceleration off to save its memory"
}

public enum AcceleratedGraphicsError: Error, Equatable, Sendable, CustomStringConvertible {
    case notOnThisMachine

    public var description: String {
        switch self {
        case .notOnThisMachine:
            "3D acceleration is for Linux machines with a display."
        }
    }
}
