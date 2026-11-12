import Foundation

// The ramfb tells of no change, so the view samples it; the GPU wakes the view itself (ADR-0048).
struct RedrawSchedule: Equatable {
    enum Link: Equatable {
        case paused
        // In step with the screen, at the rates of `FramePacing`.
        case everyFrame
        case steady(framesPerSecond: Int)
    }

    var isVisible = false
    var showsGPU = false
    // A frame the view has not drawn yet, or the guest's last within the pacing's hold.
    var isWoken = false

    static let ramfbRate = 30
    static let fallbackSampling = Duration.milliseconds(500)

    var link: Link {
        guard isVisible else { return .paused }
        guard showsGPU else { return .steady(framesPerSecond: Self.ramfbRate) }
        return isWoken ? .everyFrame : .paused
    }

    var ramfbSampling: Duration? {
        isVisible && showsGPU ? Self.fallbackSampling : nil
    }
}
