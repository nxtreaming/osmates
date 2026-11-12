import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesHypervisor

// The engine's window draws the guest's frames at the Mac screen's rate, 120 Hz on ProMotion, 60 where the screen says
// nothing, and lets the link stop once the guest stops drawing (ADR-0189).
@Suite struct FramePacingTests {
    typealias Range = FramePacing<ManualClock>.Range

    @Test func takesAProMotionScreensRate() {
        let pacing = FramePacing(clock: ManualClock(), screenRate: 120)
        #expect(pacing.range == Range(minimum: 60, maximum: 120, preferred: 120))
    }

    @Test func fallsBackTo60HzOnAScreenWithoutIt() {
        for screen in [60, 0, -1, nil] {
            let pacing = FramePacing(clock: ManualClock(), screenRate: screen)
            #expect(pacing.range == Range(minimum: 60, maximum: 60, preferred: 60), "\(String(describing: screen))")
        }
    }

    // The guest draws at most at its EDID's 120 Hz; a slower screen's own rate is the floor too.
    @Test func keepsWithinTheGuestsRatesAndTheScreens() {
        #expect(
            FramePacing(clock: ManualClock(), screenRate: 144).range == Range(minimum: 60, maximum: 144, preferred: 120)
        )
        #expect(
            FramePacing(clock: ManualClock(), screenRate: 50).range == Range(minimum: 50, maximum: 50, preferred: 50))
    }

    // The window moved from the built-in ProMotion screen to a 60 Hz one, and back.
    @Test func followsTheWindowsScreen() {
        var pacing = FramePacing(clock: ManualClock(), screenRate: 120)
        pacing.follow(screenRate: 60)
        #expect(pacing.range.preferred == 60 && pacing.range.maximum == 60)
        pacing.follow(screenRate: nil)
        #expect(pacing.range.preferred == 60)
        pacing.follow(screenRate: 120)
        #expect(pacing.range.preferred == 120)
    }

    @Test func runsOnForTheHoldAfterTheLastFrame() {
        let clock = ManualClock()
        var pacing = FramePacing(clock: clock, screenRate: 120)
        #expect(!pacing.isDrawing, "nothing came yet")
        pacing.saw(newFrame: true)
        #expect(pacing.isDrawing)
        for _ in 0..<29 {
            clock.advance(by: .microseconds(8_333))
            pacing.saw(newFrame: false)
        }
        #expect(pacing.isDrawing, "29 steps at 120 Hz without a frame, 242 ms")
        clock.advance(by: FramePacing<ManualClock>.hold - .microseconds(29 * 8_333))
        pacing.saw(newFrame: false)
        #expect(!pacing.isDrawing, "250 ms after the last frame")
    }

    // A guest drawing at 120 Hz with a late frame now and then keeps the link running between them.
    @Test func aFrameStartsTheHoldAgain() {
        let clock = ManualClock()
        var pacing = FramePacing(clock: clock, screenRate: 120)
        for step in 0..<240 {
            clock.advance(by: .microseconds(8_333))
            pacing.saw(newFrame: step % 7 != 3)
            #expect(pacing.isDrawing, "step \(step)")
        }
        clock.advance(by: FramePacing<ManualClock>.hold)
        #expect(!pacing.isDrawing)
        pacing.saw(newFrame: true)
        #expect(pacing.isDrawing)
    }

    @Test func forgetsItsFramesWhenTheWindowGoesOffScreen() {
        let clock = ManualClock()
        var pacing = FramePacing(clock: clock, screenRate: 120)
        pacing.saw(newFrame: true)
        pacing.forget()
        #expect(!pacing.isDrawing)
    }
}
