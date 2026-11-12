import Foundation
import OSMatesGPU

// The display link's rates while the guest draws: the most frames a second of the Mac screen the window is on, 120 on
// ProMotion, which is also the fastest the engine's EDID offers, and 60 on a screen that gives none. The link runs on
// for `hold` after the guest's last new frame, so a guest that draws on keeps its screen at that rate between frames,
// and stops after it (ADR-0189).
struct FramePacing<C: Clock> where C.Duration == Duration {
    // A `CAFrameRateRange` in frames a second.
    struct Range: Equatable {
        var minimum: Int
        var maximum: Int
        var preferred: Int
    }

    static var fallbackRate: Int { 60 }
    static var fastestGuestRate: Int { EDID.offeredHighRefreshRate }
    static var hold: Duration { .milliseconds(250) }

    let clock: C
    private(set) var screenRate: Int
    private var lastFrame: C.Instant?

    // `screenRate` is `NSScreen.maximumFramesPerSecond`, nil without a screen.
    init(clock: C, screenRate: Int? = nil) {
        self.clock = clock
        self.screenRate = Self.rate(ofScreen: screenRate)
    }

    mutating func follow(screenRate: Int?) {
        self.screenRate = Self.rate(ofScreen: screenRate)
    }

    // Whether a look at the display found a frame the view had not drawn.
    mutating func saw(newFrame: Bool) {
        if newFrame {
            lastFrame = clock.now
        }
    }

    // The view left its window: frames before that keep nothing running.
    mutating func forget() {
        lastFrame = nil
    }

    var isDrawing: Bool {
        guard let lastFrame else { return false }
        return lastFrame.duration(to: clock.now) < Self.hold
    }

    var range: Range {
        let preferred = min(screenRate, Self.fastestGuestRate)
        return Range(minimum: min(Self.fallbackRate, preferred), maximum: screenRate, preferred: preferred)
    }

    private static func rate(ofScreen rate: Int?) -> Int {
        guard let rate, rate > 0 else { return fallbackRate }
        return rate
    }
}
