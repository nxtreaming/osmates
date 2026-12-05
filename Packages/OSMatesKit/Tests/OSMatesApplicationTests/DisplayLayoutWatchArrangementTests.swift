import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesApplication
@testable import OSMatesDomain

// In Full Screen on All Displays the Mac arranges the guest's displays: its arrangement goes to the desktop with its
// first report or at once, and once more after a report that differs; first sight places nothing (ADR-0226).
extension DisplayLayoutWatchTests {
    // Display 1 on a screen left of the menu bar screen: at scale 1 in pixels, display 0 at (1280, 0), 1 at (0, 182).
    static let mac = MacArrangement(screens: [
        0: MacScreen(id: "menu", frame: MacRect(x: 0, y: 0, width: 1512, height: 982)),
        1: MacScreen(id: "left", frame: MacRect(x: -1280, y: 0, width: 1280, height: 800)),
    ])
    static let macPlaces = [DesktopPlace(display: 0, x: 1280, y: 0), DesktopPlace(display: 1, x: 0, y: 182)]

    @Test func theMacsArrangementGoesOnceMoreAfterAReportThatDiffers() async {
        agent.desktopLayout = Self.layout()
        let watch = watch()
        await watch.follow(agent)
        await eventually { self.applied.last?.1 == .agent }

        await watch.arrange(Self.mac, scale: 1)
        #expect(agent.arrangements == [Self.macPlaces])
        #expect(applied.last?.0?.display(1).map { [$0.x, $0.y] } == [0, 182], "the pointer maps by what it applied")

        agent.desktopLayout = Self.layout()
        await eventually { self.agent.arrangements.count == 2 }
        #expect(agent.arrangements.last == Self.macPlaces, "pushed again once")

        agent.desktopLayout = Self.layout((1920, 40))
        await eventually { !self.applied.logs.withLock { $0.isEmpty } }
        #expect(agent.arrangements.count == 2, "a desktop that keeps its own is logged")
        #expect(applied.logs.withLock { $0 }.contains { $0.contains("keeps a layout of its own") })
        #expect(applied.last?.0?.display(1)?.y == 40, "and maps by its report")
        await watch.stop()
    }

    @Test func theMacsArrangementWaitsForTheFirstReport() async {
        let watch = watch()
        await watch.arrange(Self.mac, scale: 1)
        #expect(agent.arrangements.isEmpty)
        agent.desktopLayout = Self.layout()
        await watch.follow(agent)
        await eventually { self.agent.arrangements.count == 1 }
        #expect(agent.arrangements == [Self.macPlaces])
        await watch.stop()
    }

    // A display the Mac arranged keeps its place once the guest arranges again.
    @Test func noFirstSightPlacementWhileTheMacArranges() async {
        let watch = watch()
        await watch.arrange(Self.mac, scale: 1)
        agent.keepsItsLayout = true
        agent.desktopLayout = Self.layout((0, 0))
        await watch.follow(agent)
        await eventually { self.agent.arrangements.count == 2 }
        #expect(agent.arrangements.allSatisfy { $0 == Self.macPlaces }, "no place of first sight among them")

        await watch.arrange(nil, scale: 1)
        agent.desktopLayout = Self.layout((0, 0))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(agent.arrangements.count == 2, "the guest arranges again, from what it has")
        await watch.stop()
    }

    // A desktop that refuses the Mac's arrangement, as X11 does past 8192 pixels, gets a display that covers another
    // placed beside it, as at first sight.
    @Test func aDesktopThatRefusesTheArrangementGetsItsDisplaysApart() async {
        let apart = MacArrangement(screens: [
            0: MacScreen(id: "menu", frame: MacRect(x: 0, y: 0, width: 1920, height: 1200)),
            1: MacScreen(id: "far", frame: MacRect(x: -3000, y: 0, width: 1280, height: 800)),
        ])
        let watch = watch()
        await watch.arrange(apart, scale: 1)
        agent.desktopLayout = Self.layout((0, 0))
        agent.widestLayout = 4000
        await watch.follow(agent)
        await eventually { self.agent.arrangements.count >= 2 }
        #expect(
            agent.arrangements.prefix(2) == [
                [DesktopPlace(display: 0, x: 3000, y: 0), DesktopPlace(display: 1, x: 0, y: 0)],
                [DesktopPlace(display: 1, x: 1920, y: 0)],
            ])
        await eventually { self.applied.last?.0?.display(1)?.x == 1920 }
        #expect(applied.last?.0?.display(1).map { [$0.x, $0.y] } == [1920, 0])
        await watch.stop()
    }

    // X11 lays out in pixels: the Mac's points times the machine's one scale, each display after its neighbour on the
    // left at the size the desktop shows it.
    @Test func aDesktopInPixelsTakesPointsTimesTheMachinesScale() async {
        agent.desktopLayout = Self.layout()
        let watch = watch()
        await watch.follow(agent)
        await eventually { self.applied.last?.1 == .agent }
        await watch.arrange(Self.mac, scale: 2)
        #expect(
            agent.arrangements == [[DesktopPlace(display: 0, x: 1280, y: 0), DesktopPlace(display: 1, x: 0, y: 364)]])
        await watch.stop()
    }
}
