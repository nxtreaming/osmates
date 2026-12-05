import Foundation
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication
@testable import OSMatesDomain

// The guest agent's layout reaches the machine through one long poll at a time; a bad report keeps the last good one,
// a greeter goes back to the engine's guess, and a desktop the agent can't read stops the watch (ADR-0226).
@Suite(.timeLimit(.minutes(1))) struct DisplayLayoutWatchTests {
    final class Applied: Sendable {
        let layouts = Mutex<[(DesktopLayout?, DesktopLayoutSource)]>([])
        let connected = Mutex<Set<Int>>([0, 1])
        let logs = Mutex<[String]>([])

        var last: (DesktopLayout?, DesktopLayoutSource)? {
            layouts.withLock { $0.last }
        }
    }

    let agent = FakeGuestAgent()
    let applied = Applied()

    func watch() -> DisplayLayoutWatch {
        let applied = applied
        return DisplayLayoutWatch(
            apply: { layout, source in applied.layouts.withLock { $0.append((layout, source)) } },
            connected: { applied.connected.withLock { $0 } },
            log: { line in applied.logs.withLock { $0.append(line) } },
            timing: DisplayLayoutWatch.Timing(
                watch: .milliseconds(50), notSignedIn: .milliseconds(10), failure: .milliseconds(10)))
    }

    static func layout(_ second: (x: Int, y: Int) = (1920, 0)) -> DesktopLayout {
        DesktopLayout(
            desktop: "x11", units: .pixels,
            displays: [
                DesktopLayout.Display(display: 0, connector: "Virtual-1", x: 0, y: 0, width: 1920, height: 1200),
                DesktopLayout.Display(
                    display: 1, connector: "Virtual-2", x: second.x, y: second.y, width: 1280, height: 800),
            ])
    }

    func eventually(_ condition: @escaping () -> Bool) async {
        for _ in 0..<400 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func eachNewGenerationReachesTheMachine() async {
        agent.desktopLayout = Self.layout()
        let watch = watch()
        await watch.follow(agent)
        await eventually { self.applied.last?.1 == .agent }
        #expect(applied.last?.0?.display(1)?.x == 1920)
        agent.desktopLayout = Self.layout((1920, 100))
        await eventually { self.applied.last?.0?.display(1)?.y == 100 }
        #expect(applied.last?.0?.display(1)?.y == 100)
        await watch.stop()
    }

    @Test func aBadReportKeepsTheLastGoodLayout() async {
        agent.desktopLayout = Self.layout()
        let watch = watch()
        await watch.follow(agent)
        await eventually { self.applied.last?.1 == .agent }
        applied.connected.withLock { $0 = [0] }
        agent.desktopLayout = Self.layout((1920, 50))
        await eventually { !self.applied.logs.withLock { $0.isEmpty } }
        #expect(applied.last?.0?.display(1)?.y == 0, "a report of a port without a monitor is not used")
        #expect(applied.logs.withLock { $0 }.count == 1, "logged once")
        await watch.stop()
    }

    @Test func aGreeterGoesBackToTheDevicesGuess() async {
        agent.desktopLayout = Self.layout()
        let watch = watch()
        await watch.follow(agent)
        await eventually { self.applied.last?.1 == .agent }
        agent.desktopLayout = nil
        await eventually { self.applied.last?.1 == .device }
        #expect(applied.last?.0 == nil)
        agent.desktopLayout = Self.layout()
        await eventually { self.applied.last?.1 == .agent }
        await watch.stop()
    }

    // An agent that starts again at a greeter drops the machine to its guess; one that reports the same layout after a
    // guest restart gives it back.
    @Test func aNewConnectionsFirstAnswerReachesTheMachine() async {
        agent.desktopLayout = Self.layout()
        let watch = watch()
        await watch.follow(agent)
        await eventually { self.applied.last?.1 == .agent }
        await watch.follow(FakeGuestAgent())
        await eventually { self.applied.last?.1 == .device }
        #expect(applied.last?.0 == nil, "the session's layout stays behind no more")
        await watch.follow(agent)
        await eventually { self.applied.last?.1 == .agent }
        let restarted = FakeGuestAgent()
        restarted.desktopLayout = Self.layout()
        let count = applied.layouts.withLock { $0.count }
        await watch.follow(restarted)
        await eventually { self.applied.layouts.withLock { $0.count } > count }
        #expect(applied.layouts.withLock { $0.count } == count + 1, "the same layout again, once")
        #expect(applied.last?.1 == .agent)
        await watch.stop()
    }

    @Test func aDesktopTheAgentCantReadStopsTheWatch() async {
        let reason = "the agent reads display layouts on X11, GNOME, Plasma and Hyprland"
        agent.desktopLayoutRefusal = .guestFeatureUnavailable(reason)
        let watch = watch()
        await watch.follow(agent)
        await eventually { self.applied.last?.1 == .unreadable(reason) }
        let watches = agent.layoutWatches
        try? await Task.sleep(for: .milliseconds(100))
        #expect(agent.layoutWatches == watches, "no watch after it")
        #expect(applied.last?.1.takesEveryDisplay == false)
    }

    // X.Org shows a new output over the first; the host places it once to the right of the rightmost.
    @Test func placesADisplayShownOverAnotherOnce() async {
        agent.desktopLayout = Self.layout((0, 0))
        let watch = watch()
        await watch.follow(agent)
        await eventually { self.applied.last?.0?.display(1)?.x == 1920 }
        #expect(agent.arrangements == [[DesktopPlace(display: 1, x: 1920, y: 0)]])
        agent.desktopLayout = Self.layout((0, 0))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(agent.arrangements.count == 1, "the person's own arrangement stays")
        await watch.stop()
    }

    @Test func firstSightPlacementLeavesAnExtendedDesktop() {
        var placement = FirstSightPlacement()
        #expect(placement.places(for: Self.layout()) == nil)
        var mirrored = Self.layout((0, 0))
        mirrored.displays.append(
            DesktopLayout.Display(display: 2, connector: "Virtual-3", x: 0, y: 0, width: 1024, height: 768))
        #expect(placement.places(for: mirrored) == [DesktopPlace(display: 2, x: 1920, y: 0)], "display 1 was seen")
        placement.connectionsChanged(to: [0, 1])
        #expect(
            placement.places(for: mirrored) == [DesktopPlace(display: 2, x: 1920, y: 0)], "a new sight after it left")
        var fresh = FirstSightPlacement()
        #expect(
            fresh.places(for: mirrored) == [
                DesktopPlace(display: 1, x: 1920, y: 0), DesktopPlace(display: 2, x: 3200, y: 0),
            ])
    }

    // X.Org's screen is at most 8192 pixels wide on virtio_gpu, so four Retina displays of 2560 make two rows; a
    // Wayland desktop's logical layout has no such screen.
    @Test(arguments: [(2560, 1600), (4088, 2000)])
    func firstSightPlacementStartsARowBelowPastX11sScreen(width: Int, height: Int) {
        let stacked = (0..<4).map {
            DesktopLayout.Display(display: $0, connector: "Virtual-\($0 + 1)", x: 0, y: 0, width: width, height: height)
        }
        var placement = FirstSightPlacement()
        let places = placement.places(for: DesktopLayout(desktop: "x11", units: .pixels, displays: stacked))
        let expected =
            width == 2560
            ? [
                DesktopPlace(display: 1, x: 2560, y: 0), DesktopPlace(display: 2, x: 5120, y: 0),
                DesktopPlace(display: 3, x: 0, y: 1600),
            ]
            : [
                DesktopPlace(display: 1, x: 4088, y: 0), DesktopPlace(display: 2, x: 0, y: 2000),
                DesktopPlace(display: 3, x: 4088, y: 2000),
            ]
        #expect(places == expected)
        var logical = FirstSightPlacement()
        #expect(
            logical.places(for: DesktopLayout(desktop: "gnome", units: .logical, displays: stacked))?.last
                == DesktopPlace(display: 3, x: 3 * width, y: 0))
    }
}
