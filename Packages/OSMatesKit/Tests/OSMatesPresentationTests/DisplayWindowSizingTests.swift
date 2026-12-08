import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

// A machine's window and its display size follow each other, on both engines (ADR-0044, ADR-0048).
@Suite struct DisplayWindowSizingTests {
    typealias Size = DisplayWindowSizing.Size

    let start = ContinuousClock.now
    // The content a window may have on a 14-inch MacBook Pro's screen.
    let screen = Size(width: 1512, height: 920)

    let largeScreen = Size(width: 2560, height: 1400)

    // A Windows window on the engine that has opened at the display's size.
    func windows(_ width: Int = 2880, _ height: Int = 1800, scale: Int = 2) -> DisplayWindowSizing {
        var sizing = unopened(width, height, scale: scale)
        sizing.opened()
        return sizing
    }

    func unopened(_ width: Int = 2880, _ height: Int = 1800, scale: Int = 2) -> DisplayWindowSizing {
        DisplayWindowSizing(
            display: DisplaySpec(width: width, height: height, scale: scale), engine: .hypervisor, system: .windows)
    }

    func request(_ width: Int, _ height: Int, scale: Int = 2) -> DisplayWindowSizing.Action {
        .request(DisplaySpec(width: width, height: height, scale: scale))
    }

    func shown(_ width: Int, _ height: Int, scale: Int = 2) -> DisplaySpec {
        DisplaySpec(width: width, height: height, scale: scale)
    }

    @Test func asksOnceWhenALiveResizeEnds() {
        var sizing = windows()
        sizing.liveResizeStarted()
        #expect(sizing.contentChanged(to: Size(width: 1300, height: 850), at: start) == nil)
        #expect(sizing.liveResizeEnded(content: Size(width: 1300, height: 850)) == [request(2600, 1700)])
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

    // Zoom, full screen, the toolbar shown or hidden: the bounds change without a live resize.
    @Test func asksAfterZoomFullScreenToolbarAndScreenScaleChanges() throws {
        var sizing = windows()
        let changed = sizing.contentChanged(to: Size(width: 1512, height: 920), at: start)
        let deadline = try #require(changed)
        #expect(deadline == start + .milliseconds(250))
        #expect(sizing.settle(at: start + .milliseconds(100)) == [])
        #expect(sizing.settle(at: deadline) == [request(3024, 1840)])
        var mac = macOS()
        #expect(mac.screenScaleChanged(to: 2, content: Size(width: 1440, height: 900)) == [request(2880, 1800)])
    }

    // On a 5K screen with the menu bar hidden, the content is the whole screen, which Windows takes (ADR-0206).
    @Test func asksForTheFullScreenContentSize() throws {
        var sizing = windows()
        let changed = sizing.contentChanged(to: Size(width: 2560, height: 1440), at: start)
        let deadline = try #require(changed)
        #expect(sizing.settle(at: deadline) == [request(5120, 2880)])
    }

    @Test func ignoresItsOwnChanges() {
        var sizing = windows()
        let actions = sizing.shows(shown(2560, 1600), content: Size(width: 1440, height: 900), screen: screen)
        #expect(actions == [.resizeWindow(Size(width: 1280, height: 800))])
        #expect(sizing.contentChanged(to: Size(width: 1280, height: 800), at: start) == nil)
        #expect(sizing.contentChanged(to: Size(width: 1300, height: 800), at: start) != nil, "a person's is not")
    }

    // AppKit gives the window each frame it sets twice; a mode the window cannot fit leaves a smaller size.
    @Test func asksNothingForAModeItShowsSmaller() {
        var sizing = windows(1600, 1000, scale: 1)
        let actions = sizing.shows(
            shown(3840, 2400, scale: 1), content: Size(width: 1600, height: 1000),
            screen: Size(width: 2560, height: 1280))
        #expect(actions == [.resizeWindow(Size(width: 2048, height: 1280))])
        #expect(sizing.contentChanged(to: Size(width: 2048, height: 1280), at: start) == nil)
        #expect(sizing.contentChanged(to: Size(width: 2048, height: 1280), at: start) == nil)
        #expect(sizing.settle(at: start + .seconds(1)) == [])
    }

    @Test func incrementsFollowTheScale() {
        #expect(windows().resizeIncrements == Size(width: 4, height: 1))
        #expect(windows(1920, 1200, scale: 1).resizeIncrements == Size(width: 8, height: 1))
        #expect(linux().resizeIncrements == Size(width: 8, height: 1), "Linux's widths go in steps of 8 (ADR-0136)")
    }

    // After zoom the width is rounded down to a multiple of 8 pixels, and the window letterboxes the rest.
    @Test func roundsZoomedSizesAndFitsThemToTheRule() {
        var sizing = windows()
        #expect(sizing.liveResizeEnded(content: Size(width: 1512.5, height: 945)) == [request(3024, 1890)])
        var small = windows()
        #expect(small.liveResizeEnded(content: Size(width: 900, height: 600)) == [request(2160, 1440)])
        var huge = windows(1920, 1200, scale: 1)
        #expect(huge.liveResizeEnded(content: Size(width: 6016, height: 3384)) == [request(5456, 3072, scale: 1)])
    }

    // Opening never changes the size an agent chose: the window shows it fitted.
    @Test func sendsNoRequestOnOpening() {
        var sizing = unopened()
        #expect(sizing.openingContentSize(screen: screen) == Size(width: 1178, height: 736), "80% of the screen")
        #expect(sizing.openingContentSize(screen: largeScreen) == Size(width: 1440, height: 900))
        sizing.opened()
        #expect(sizing.settle(at: start + .seconds(1)) == [], "opening asked nothing")
    }

    // A person's resize may have grown the display past the share a new window takes (ADR-0245 point 8).
    @Test func reopensAtItsDisplaysSizeWithinTheWholeScreen() {
        let grown = unopened(2800, 1700)
        #expect(grown.openingContentSize(screen: screen) == Size(width: 1210, height: 734), "80% of the screen")
        #expect(grown.reopeningContentSize(screen: screen) == Size(width: 1400, height: 850))
        #expect(unopened(3200, 2000).reopeningContentSize(screen: screen) == Size(width: 1472, height: 920))
        #expect(grown.reopeningContentSize(screen: nil) == Size(width: 1400, height: 850))
    }

    // Screenshots of a Virtualization.framework machine are of its window: one that fits opens pixel for pixel.
    @Test func aVirtualizationWindowOpensAtItsDisplaysSizeWhenTheScreenHoldsIt() {
        let testGuest = DisplayWindowSizing(
            display: DisplaySpec(width: 1024, height: 768), engine: .virtualization, system: .linux)
        #expect(testGuest.openingContentSize(screen: Size(width: 1920, height: 894)) == Size(width: 1024, height: 768))
        #expect(
            macOS().openingContentSize(screen: Size(width: 1512, height: 920)) == Size(width: 1472, height: 920),
            "scaled down only as far as the screen needs")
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
            sizing.shows(shown(1680, 1050, scale: 1), content: content, screen: nil)
                == [.resizeWindow(Size(width: 1680, height: 1050))])
        // A size the window asked for needs no following, and neither do the ones before it.
        _ = sizing.liveResizeEnded(content: Size(width: 1600, height: 1000))
        _ = sizing.liveResizeEnded(content: Size(width: 1440, height: 900))
        #expect(sizing.shows(shown(1600, 1000, scale: 1), content: content, screen: nil) == [])
        #expect(sizing.shows(shown(1440, 900, scale: 1), content: content, screen: nil) == [])
    }

    // Windows' Settings can choose 800 x 600, which the machine does not take: the window letterboxes it.
    @Test func ignoresAGuestSizeThatFailsTheRule() {
        var sizing = windows(1920, 1200, scale: 1)
        #expect(sizing.shows(shown(800, 600, scale: 1), content: Size(width: 1920, height: 1200), screen: nil) == [])
    }

    @Test func setsThePointsWhenOnlyTheScaleChanges() {
        var sizing = windows(2880, 1800, scale: 1)
        #expect(
            sizing.shows(shown(2880, 1800), content: Size(width: 2880, height: 1800), screen: nil)
                == [.resizeWindow(Size(width: 1440, height: 900))])
        #expect(sizing.requestScale == 2 && sizing.minimumContentSize == Size(width: 1024, height: 720))
        #expect(sizing.shows(shown(2880, 1800), content: Size(width: 1440, height: 900), screen: nil) == [])
    }

    @Test func returnsToTheShownSizeWhenARequestFails() {
        var sizing = linux()
        #expect(sizing.liveResizeEnded(content: Size(width: 1000, height: 700)) == [request(1000, 700, scale: 1)])
        #expect(
            sizing.requestFailed(content: Size(width: 1000, height: 700), screen: nil)
                == [.resizeWindow(Size(width: 1280, height: 800))])
        #expect(sizing.contentChanged(to: Size(width: 1280, height: 800), at: start) == nil, "its own change")
    }

    // The window letterboxes the frame it has until the display shows the size.
    @Test func keepsItsSizeWhileARequestIsPending() {
        var sizing = linux()
        _ = sizing.liveResizeEnded(content: Size(width: 1000, height: 700))
        #expect(sizing.shows(shown(1280, 800, scale: 1), content: Size(width: 1000, height: 700), screen: nil) == [])
        #expect(sizing.shows(shown(1000, 700, scale: 1), content: Size(width: 1000, height: 700), screen: nil) == [])
    }

    // A Linux display asks at its own scale on either GPU, whatever the screen's (ADR-0157).
    @Test func linuxDisplaysAskAtTheirScale() {
        var sizing = linux(screenScale: 2)
        #expect(sizing.requestScale == 1)
        #expect(sizing.liveResizeEnded(content: Size(width: 1024, height: 640)) == [request(1024, 640, scale: 1)])
        #expect(sizing.screenScaleChanged(to: 1, content: Size(width: 1024, height: 640)) == [])
        var retina = DisplayWindowSizing(
            display: DisplaySpec(width: 2880, height: 1800, scale: 2), engine: .virtualization, system: .linux)
        retina.opened()
        #expect(retina.requestScale == 2)
        #expect(retina.openingContentSize(screen: nil) == Size(width: 1440, height: 900))
        #expect(retina.resizeIncrements == Size(width: 4, height: 1), "8 pixels, and 2 for a point")
        #expect(retina.minimumContentSize == Size(width: 160, height: 160))
        #expect(retina.liveResizeEnded(content: Size(width: 1512, height: 920)) == [request(3024, 1840)])
        #expect(retina.liveResizeEnded(content: Size(width: 1512, height: 920.5)) == [], "the same whole points")
        #expect(
            retina.liveResizeEnded(content: Size(width: 2560, height: 1415)) == [request(4088, 2258)],
            "a 5K screen's, inside the EDID's 12 bits")
        #expect(retina.shows(shown(4088, 2258), content: Size(width: 2560, height: 1415), screen: nil) == [])
    }

    // A Mac display asks for the screen's pixels, which macOS draws sharp in a HiDPI mode.
    @Test func macDisplaysAskAtTheScreensScale() {
        var sizing = macOS(screenScale: 2)
        #expect(sizing.openingContentSize(screen: nil) == Size(width: 1920, height: 1200), "shown at its own scale")
        #expect(sizing.liveResizeEnded(content: Size(width: 1440, height: 900)) == [request(2880, 1800)])
        var plain = macOS(screenScale: 1)
        #expect(plain.liveResizeEnded(content: Size(width: 1440, height: 900)) == [request(1440, 900, scale: 1)])
    }

    @Test func minimumIsTheRulesSmallestSize() {
        #expect(windows().minimumContentSize == Size(width: 1024, height: 720))
        #expect(windows(1920, 1200, scale: 1).minimumContentSize == Size(width: 1024, height: 720))
        let engineLinux = DisplayWindowSizing(
            display: DisplaySpec(width: 1280, height: 800), engine: .hypervisor, system: .linux)
        #expect(engineLinux.minimumContentSize == Size(width: 640, height: 480))
        #expect(macOS(screenScale: 2).minimumContentSize == Size(width: 160, height: 160))
    }

    func linux(screenScale: Int = 1) -> DisplayWindowSizing {
        var sizing = DisplayWindowSizing(
            display: DisplaySpec(width: 1280, height: 800), engine: .virtualization, system: .linux,
            screenScale: screenScale)
        sizing.opened()
        return sizing
    }

    func macOS(screenScale: Int = 1) -> DisplayWindowSizing {
        var sizing = DisplayWindowSizing(
            display: DisplaySpec(width: 1920, height: 1200), engine: .virtualization, system: .macOS,
            screenScale: screenScale)
        sizing.opened()
        return sizing
    }
}
