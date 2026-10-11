import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesHypervisor

// An engine window and its display size follow each other (ADR-0044).
@Suite struct DisplayWindowSizingTests {
    typealias Size = DisplayWindowSizing.Size

    let start = ContinuousClock.now
    // The content a window may have on a 14-inch MacBook Pro's screen.
    let screen = Size(width: 1512, height: 920)

    let largeScreen = Size(width: 2560, height: 1400)

    // A window that has opened at the display's size.
    func windows(_ width: Int = 2880, _ height: Int = 1800, scale: Int = 2) -> DisplayWindowSizing {
        var sizing = unopened(width, height, scale: scale)
        let content = Size(width: Double(width) / Double(scale), height: Double(height) / Double(scale))
        _ = sizing.opened(content: content, screen: nil)
        return sizing
    }

    func unopened(_ width: Int = 2880, _ height: Int = 1800, scale: Int = 2) -> DisplayWindowSizing {
        DisplayWindowSizing(display: DisplaySpec(width: width, height: height, scale: scale), system: .windows)
    }

    @Test func asksOnceWhenALiveResizeEnds() {
        var sizing = windows()
        sizing.liveResizeStarted()
        #expect(sizing.contentChanged(to: Size(width: 1300, height: 850), at: start) == nil)
        #expect(
            sizing.liveResizeEnded(content: Size(width: 1300, height: 850)) == [.request(width: 2600, height: 1700)])
        #expect(sizing.liveResizeEnded(content: Size(width: 1300, height: 850)) == [], "it asked already")
    }

    @Test func asksNothingDuringALiveResize() {
        var sizing = windows()
        sizing.liveResizeStarted()
        for width in stride(from: 1440.0, to: 1200, by: -4) {
            #expect(sizing.contentChanged(to: Size(width: width, height: 900), at: start) == nil)
        }
        #expect(sizing.settle(at: start + .seconds(1)) == [])
    }

    // Zoom and full screen change the bounds without a live resize.
    @Test func waits250msForOtherChanges() throws {
        var sizing = windows()
        let changed = sizing.contentChanged(to: Size(width: 1512, height: 920), at: start)
        let deadline = try #require(changed)
        #expect(deadline == start + .milliseconds(250))
        #expect(sizing.settle(at: start + .milliseconds(100)) == [])
        #expect(sizing.settle(at: deadline) == [.request(width: 3024, height: 1840)])
    }

    @Test func ignoresItsOwnChanges() {
        var sizing = windows()
        let actions = sizing.shows(
            width: 2560, height: 1600, isGPU: true, content: Size(width: 1440, height: 900), screen: screen)
        #expect(actions == [.resizeWindow(Size(width: 1280, height: 800))])
        #expect(sizing.contentChanged(to: Size(width: 1280, height: 800), at: start) == nil)
        #expect(sizing.contentChanged(to: Size(width: 1300, height: 800), at: start) != nil, "a person's is not")
    }

    // AppKit gives the window's view each frame it sets twice; a mode the window cannot fit leaves a smaller size.
    @Test func asksNothingForAModeItShowsSmaller() {
        var sizing = windows(1600, 1000, scale: 1)
        let actions = sizing.shows(
            width: 3840, height: 2400, isGPU: true, content: Size(width: 1600, height: 1000),
            screen: Size(width: 2560, height: 1280))
        #expect(actions == [.resizeWindow(Size(width: 2048, height: 1280))])
        #expect(sizing.contentChanged(to: Size(width: 2048, height: 1280), at: start) == nil)
        #expect(sizing.contentChanged(to: Size(width: 2048, height: 1280), at: start) == nil)
        #expect(sizing.settle(at: start + .seconds(1)) == [])
    }

    @Test func incrementsFollowTheScale() {
        #expect(windows().resizeIncrements == Size(width: 4, height: 1))
        #expect(windows(1920, 1200, scale: 1).resizeIncrements == Size(width: 8, height: 1))
    }

    // After zoom the width is rounded down to a multiple of 8 pixels, and the view letterboxes the rest.
    @Test func roundsZoomedSizesAndFitsThemToTheRule() {
        var sizing = windows()
        #expect(
            sizing.liveResizeEnded(content: Size(width: 1512.5, height: 945)) == [.request(width: 3024, height: 1890)])
        var small = windows()
        #expect(small.liveResizeEnded(content: Size(width: 900, height: 600)) == [.request(width: 2160, height: 1440)])
        var huge = windows(1920, 1200, scale: 1)
        #expect(huge.liveResizeEnded(content: Size(width: 6016, height: 3384)) == [.request(width: 4088, height: 2299)])
    }

    @Test func asksForTheFittedSizeOnOpening() {
        var sizing = unopened()
        let opening = sizing.openingContentSize(screen: screen)
        #expect(opening == Size(width: 1178, height: 736), "80% of the screen")
        // The window takes whole steps of the rule, so nothing is letterboxed.
        #expect(
            sizing.opened(content: opening, screen: screen) == [
                .request(width: 2352, height: 1472), .resizeWindow(Size(width: 1176, height: 736)),
            ])
        #expect(sizing.opened(content: Size(width: 1176, height: 736), screen: screen) == [], "it opens once")
    }

    @Test func asksNothingOnOpeningWhenTheSizeFits() {
        var sizing = unopened()
        let opening = sizing.openingContentSize(screen: largeScreen)
        #expect(opening == Size(width: 1440, height: 900))
        #expect(sizing.opened(content: opening, screen: largeScreen) == [])
    }

    // A .unifiedCompact toolbar given to a window of 1280 x 800 points leaves it 1280 x 832 on macOS 27.
    @Test func takesTheDisplaysSizeOnOpeningWhateverTheToolbarLeft() {
        var sizing = unopened(2560, 1600)
        #expect(
            sizing.opened(content: Size(width: 1280, height: 832), screen: largeScreen) == [
                .resizeWindow(Size(width: 1280, height: 800))
            ])
        #expect(sizing.contentChanged(to: Size(width: 1280, height: 800), at: start) == nil, "its own change")
    }

    @Test func asksNothingBeforeTheWindowOpens() {
        var sizing = unopened(2560, 1600)
        #expect(sizing.contentChanged(to: Size(width: 1280, height: 832), at: start) == nil)
        #expect(sizing.settle(at: start + .seconds(1)) == [])
        sizing.liveResizeStarted()
        #expect(sizing.liveResizeEnded(content: Size(width: 1280, height: 832)) == [])
    }

    @Test func followsAGuestSizeThatPassesTheRuleWithoutAsking() {
        var sizing = windows(1920, 1200, scale: 1)
        let content = Size(width: 1920, height: 1200)
        #expect(
            sizing.shows(width: 1680, height: 1050, isGPU: true, content: content, screen: nil)
                == [.resizeWindow(Size(width: 1680, height: 1050))])
        // A size the window asked for needs no following, and neither do the ones before it.
        _ = sizing.liveResizeEnded(content: Size(width: 1600, height: 1000))
        _ = sizing.liveResizeEnded(content: Size(width: 1440, height: 900))
        #expect(sizing.shows(width: 1600, height: 1000, isGPU: true, content: content, screen: nil) == [])
        #expect(sizing.shows(width: 1440, height: 900, isGPU: true, content: content, screen: nil) == [])
    }

    // Windows' Settings can choose 800 x 600, which the machine does not take: the window letterboxes it.
    @Test func ignoresAGuestSizeThatFailsTheRule() {
        var sizing = windows(1920, 1200, scale: 1)
        #expect(
            sizing.shows(
                width: 800, height: 600, isGPU: true, content: Size(width: 1920, height: 1200), screen: nil) == [])
    }

    @Test func setsThePointsWhenOnlyTheScaleChanges() {
        var sizing = windows(2880, 1800, scale: 1)
        let content = Size(width: 2880, height: 1800)
        #expect(
            sizing.scaleChanged(to: 2, content: content, screen: nil) == [.resizeWindow(Size(width: 1440, height: 900))]
        )
        #expect(sizing.scale == 2 && sizing.minimumContentSize == Size(width: 1024, height: 720))
        #expect(sizing.scaleChanged(to: 2, content: Size(width: 1440, height: 900), screen: nil) == [])
    }

    @Test func keepsItsSizeWhileTheRamfbShows() {
        var sizing = windows()
        #expect(
            sizing.shows(width: 1024, height: 768, isGPU: false, content: Size(width: 1440, height: 900), screen: nil)
                == [])
    }

    @Test func minimumIsTheRulesSmallestSize() {
        #expect(windows().minimumContentSize == Size(width: 1024, height: 720))
        #expect(windows(1920, 1200, scale: 1).minimumContentSize == Size(width: 1024, height: 720))
        let linux = DisplayWindowSizing(display: DisplaySpec(width: 1280, height: 800), system: .linux)
        #expect(linux.minimumContentSize == Size(width: 640, height: 480))
    }
}
