import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

// A Linux display after the first sizes from its own window and scales from its own screen, but on X11, which has one
// scale (ADR-0226).
@Suite struct DisplayWindowSizingPerDisplayTests {
    typealias Size = DisplayWindowSizing.Size

    let screen = Size(width: 1512, height: 920)

    func further(
        screenScale: Int, scaling: DisplayWindowSizing.Scaling,
        display: DisplaySpec = DisplaySpec(width: 1280, height: 800)
    ) -> DisplayWindowSizing {
        var sizing = DisplayWindowSizing(
            display: display, engine: .hypervisor, system: .linux, screenScale: screenScale, scaling: scaling)
        sizing.opened()
        return sizing
    }

    @Test func aDisplayOnAWaylandDesktopAsksAtItsScreensScale() {
        var retina = further(screenScale: 2, scaling: .screen(limit: 2))
        #expect(retina.requestScale == 2)
        #expect(
            retina.liveResizeEnded(content: Size(width: 1440, height: 900))
                == [.request(DisplaySpec(width: 2880, height: 1800, scale: 2))])
        var plain = further(screenScale: 1, scaling: .screen(limit: 2))
        #expect(
            plain.liveResizeEnded(content: Size(width: 1440, height: 900))
                == [.request(DisplaySpec(width: 1440, height: 900))], "a screen of scale 1 asks at 1")
        var off = further(screenScale: 2, scaling: .screen(limit: 1))
        #expect(
            off.liveResizeEnded(content: Size(width: 1440, height: 900))
                == [.request(DisplaySpec(width: 1440, height: 900))], "Retina off asks at 1 on a Retina screen")
    }

    @Test func aMoveToAScreenOfAnotherScaleAsksAgain() {
        var sizing = further(screenScale: 2, scaling: .screen(limit: 2))
        #expect(
            sizing.screenScaleChanged(to: 1, content: Size(width: 1440, height: 900))
                == [.request(DisplaySpec(width: 1440, height: 900))])
        #expect(sizing.screenScaleChanged(to: 1, content: Size(width: 1440, height: 900)) == [], "the same scale")
        var off = further(screenScale: 1, scaling: .screen(limit: 1))
        #expect(off.screenScaleChanged(to: 2, content: Size(width: 1440, height: 900)) == [], "Retina off stays at 1")
    }

    @Test func x11KeepsTheMachinesOneScaleOnEveryScreen() {
        var sizing = further(screenScale: 1, scaling: .fixed(2))
        #expect(sizing.requestScale == 2)
        #expect(
            sizing.liveResizeEnded(content: Size(width: 1440, height: 900))
                == [.request(DisplaySpec(width: 2880, height: 1800, scale: 2))], "a 1x screen shows it scaled down")
        #expect(sizing.screenScaleChanged(to: 2, content: Size(width: 1440, height: 900)) == [])
    }

    @Test func theDesktopsScalingAsksAgainWhenItChangesTheScale() {
        var sizing = further(screenScale: 1, scaling: .screen(limit: 2))
        #expect(
            sizing.scalingChanged(to: .fixed(2), content: Size(width: 1280, height: 800))
                == [.request(DisplaySpec(width: 2560, height: 1600, scale: 2))], "the agent says X11")
        #expect(sizing.scalingChanged(to: .fixed(2), content: Size(width: 1280, height: 800)) == [])
        var same = further(screenScale: 2, scaling: .screen(limit: 2))
        #expect(
            same.scalingChanged(to: .fixed(2), content: Size(width: 1280, height: 800)) == [],
            "the same scale asks nothing")
    }

    // The first size the guest sets a display up at is taken as it is; the window then asks for its own frame's.
    @Test func theFirstSizeIsTakenAsItIs() {
        var sizing = further(
            screenScale: 2, scaling: .screen(limit: 2), display: DisplaySpec(width: 2560, height: 1600, scale: 2))
        sizing.takes(DisplaySpec(width: 1280, height: 800))
        #expect(sizing.shown == DisplaySpec(width: 1280, height: 800))
        #expect(
            sizing.ask(for: Size(width: 1280, height: 800))
                == [.request(DisplaySpec(width: 2560, height: 1600, scale: 2))], "the frame's points at the screen's")
        #expect(
            sizing.shows(
                DisplaySpec(width: 2560, height: 1600, scale: 2), content: Size(width: 1280, height: 800),
                screen: screen)
                == [], "the answer")
    }

    // A window with a frame of its own asks for it once, when its display first shows.
    @Test func aSavedFrameAsksForItsSizeOnce() {
        var sizing = further(screenScale: 2, scaling: .screen(limit: 2))
        #expect(
            sizing.ask(for: Size(width: 1200, height: 700))
                == [.request(DisplaySpec(width: 2400, height: 1400, scale: 2))])
        #expect(sizing.ask(for: Size(width: 1200, height: 700)) == [], "it waits for that answer")
        var unopened = DisplayWindowSizing(
            display: DisplaySpec(width: 1280, height: 800), engine: .hypervisor, system: .linux, screenScale: 2,
            scaling: .screen(limit: 2))
        #expect(unopened.ask(for: Size(width: 1200, height: 700)) == [])
    }

    // The machine window keeps the display's own scale, and a Mac display its screen's, without a scaling given.
    @Test func theMachineWindowKeepsItsScaling() {
        let first = DisplayWindowSizing(
            display: DisplaySpec(width: 2560, height: 1600, scale: 2), engine: .hypervisor, system: .linux,
            screenScale: 1)
        #expect(first.scaling == .display)
        #expect(first.requestScale == 2)
        let mac = DisplayWindowSizing(
            display: DisplaySpec(width: 1920, height: 1200), engine: .virtualization, system: .macOS, screenScale: 2)
        #expect(mac.requestScale == 2)
    }
}
