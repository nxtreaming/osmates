import Foundation
import OSMatesDomain

// The guest's desktop layout as the host maps the pointer by (ADR-0226): one display/watch long poll at a time for each
// agent connection of a machine with display ports. Each report is checked against the connected ports, and a bad one
// keeps the last good layout. A greeter or a desktop still starting is asked again after a while; a desktop the agent
// can't read stops the watch for the run, with the agent's words. While the displays fill the Mac's screens, the Mac
// arranges them: its arrangement goes to the desktop, once more after a report that differs, and again whenever the
// displays' sizes move its places.
public actor DisplayLayoutWatch {
    public struct Timing: Sendable {
        // How long one watch waits in the guest, and how long after a refusal or a failure the next starts.
        public var watch: Duration
        public var notSignedIn: Duration
        public var failure: Duration

        public init(
            watch: Duration = .seconds(10), notSignedIn: Duration = .seconds(2), failure: Duration = .seconds(5)
        ) {
            self.watch = watch
            self.notSignedIn = notSignedIn
            self.failure = failure
        }
    }

    // Where the layout goes: the machine, which maps the pointer by it.
    public typealias Apply = @Sendable (_ layout: DesktopLayout?, _ source: DesktopLayoutSource) async -> Void
    // The ports with a monitor now.
    public typealias Connected = @Sendable () async -> Set<Int>

    private let apply: Apply
    private let connected: Connected
    private let log: @Sendable (String) -> Void
    private let timing: Timing
    private var task: Task<Void, Never>?
    private var placement = FirstSightPlacement()
    public private(set) var layout: DesktopLayout?
    public private(set) var source = DesktopLayoutSource.device
    private var loggedBadReport = false
    private var loggedFailure = false
    // A new connection's first answer reaches the machine even when it equals the last: a guest restart dropped the
    // machine to its guess, and an agent that starts again at a greeter leaves the session's layout behind.
    private var appliesNext = false
    private var agent: (any GuestAgent)?
    // The Mac's arrangement in Full Screen on All Displays, the machine's scale for a desktop in pixels, the places it
    // last asked this desktop for, and whether its one push more for those places went.
    private var arrangement: (mac: MacArrangement, scale: Int, pushed: [DesktopPlace]?, pushedAgain: Bool)?
    private var loggedKeptLayout = false

    public init(
        apply: @escaping Apply, connected: @escaping Connected, log: @escaping @Sendable (String) -> Void,
        timing: Timing = Timing()
    ) {
        self.apply = apply
        self.connected = connected
        self.log = log
        self.timing = timing
    }

    // A new connection's agent: the watch before it ends, and the layout stays until the new one answers.
    public func follow(_ agent: any GuestAgent) {
        task?.cancel()
        appliesNext = true
        self.agent = agent
        arrangement?.pushed = nil
        arrangement?.pushedAgain = false
        task = Task { await self.watch(agent) }
    }

    public func stop() {
        task?.cancel()
        task = nil
    }

    // The ports the host connected or disconnected, which a first sight places once each.
    public func connectionsChanged(to ports: Set<Int>) {
        placement.connectionsChanged(to: ports)
    }

    // The Mac's arrangement goes to the desktop now, or with its first report; nil gives the arranging back to the
    // guest, which keeps the layout it has.
    public func arrange(_ mac: MacArrangement?, scale: Int) async {
        guard let mac else {
            arrangement = nil
            return
        }
        arrangement = (mac, scale, nil, false)
        loggedKeptLayout = false
        await pushArrangement()
    }

    private func watch(_ agent: any GuestAgent) async {
        var after: UInt64?
        while !Task.isCancelled, agent.isConnected {
            do {
                let report = try await agent.watchDisplayLayout(after: after, waiting: timing.watch)
                after = report.generation
                loggedFailure = false
                await take(report, from: agent)
            } catch ServiceError.guestNotSignedIn {
                after = nil
                arrangement?.pushed = nil
                arrangement?.pushedAgain = false
                await use(nil, .device)
                try? await Task.sleep(for: timing.notSignedIn)
            } catch ServiceError.guestFeatureUnavailable(let reason) {
                log("The guest agent can't read the desktop's display layout: \(reason)")
                await use(nil, .unreadable(reason))
                return
            } catch ServiceError.guestAgentUnavailable {
                return
            } catch is CancellationError {
                return
            } catch {
                if !loggedFailure {
                    loggedFailure = true
                    log("The guest agent's display layout failed: \(error)")
                }
                try? await Task.sleep(for: timing.failure)
            }
        }
    }

    private func take(_ report: DesktopLayout, from agent: any GuestAgent) async {
        let ports = await connected()
        let checked: DesktopLayout
        do {
            checked = try report.checked(connected: ports)
        } catch {
            if !loggedBadReport {
                loggedBadReport = true
                log(String(describing: error))
            }
            return
        }
        loggedBadReport = false
        await use(checked, .agent)
        guard arrangement == nil else {
            placement.saw(checked)
            await followArrangement(checked)
            return
        }
        guard let places = placement.places(for: checked) else { return }
        do {
            let arranged = try await agent.arrangeDisplays(places, primary: nil, units: checked.units)
            if let applied = try? arranged.checked(connected: await connected()) {
                await use(applied, .agent)
            }
        } catch {
            log("The guest agent did not place a new display beside the others: \(error)")
        }
    }

    // A report that differs from the arrangement takes it once more, and a display that took another size since, as a
    // window that left full screen by itself, moves the places it asks for and takes them as a first push does; a
    // desktop that keeps its own after that is logged, and the pointer maps by what it reports.
    private func followArrangement(_ report: DesktopLayout) async {
        guard let arrangement else { return }
        guard let pushed = arrangement.pushed else { return await pushArrangement() }
        guard !arrangement.mac.isApplied(in: report, scale: arrangement.scale) else { return }
        let places = arrangement.mac.places(units: report.units, scale: arrangement.scale, sizes: report.sizes)
        guard places == pushed, arrangement.pushedAgain else {
            self.arrangement?.pushedAgain = places == pushed
            return await pushArrangement()
        }
        if !loggedKeptLayout {
            loggedKeptLayout = true
            log("The guest's desktop keeps a layout of its own, not the Mac's arrangement of its screens.")
        }
    }

    private func pushArrangement() async {
        guard let arrangement, let agent, agent.isConnected, let layout, source == .agent else { return }
        let places = arrangement.mac.places(units: layout.units, scale: arrangement.scale, sizes: layout.sizes)
        self.arrangement?.pushed = places
        do {
            let arranged = try await agent.arrangeDisplays(places, primary: 0, units: layout.units)
            if let applied = try? arranged.checked(connected: await connected()) {
                await use(applied, .agent)
            }
        } catch is CancellationError {
            // A newer arrangement took this one's place; the desktop refused nothing.
            return
        } catch {
            log("The guest agent did not arrange the displays as the Mac's screens are: \(error)")
            await placeApart(layout, with: agent)
        }
    }

    // A desktop that can't take the Mac's arrangement, as X11 past its 8192 pixels, gets its displays in rows, so that
    // none covers another.
    private func placeApart(_ layout: DesktopLayout, with agent: any GuestAgent) async {
        let places = FirstSightPlacement.rows(for: layout)
        do {
            let arranged = try await agent.arrangeDisplays(places, primary: 0, units: layout.units)
            if let applied = try? arranged.checked(connected: await connected()) {
                await use(applied, .agent)
            }
        } catch is CancellationError {
            return
        } catch {
            log("The guest agent did not place the displays beside each other either: \(error)")
        }
    }

    private func use(_ layout: DesktopLayout?, _ source: DesktopLayoutSource) async {
        guard appliesNext || layout != self.layout || source != self.source else { return }
        appliesNext = false
        self.layout = layout
        self.source = source
        await apply(layout, source)
    }
}

// The one place the host arranges in window mode, where the guest arranges its own displays: a display shown on
// top of another the first time the guest reports it, as X.Org does with an output it has not seen, goes once to the
// right of the rightmost, top-aligned, which mutter and Hyprland do by themselves. X.Org's one screen holds every
// output, so in pixels a display that would end past `screenLimit` goes on in a row below, from the left. Display 0
// stays (ADR-0226).
public struct FirstSightPlacement: Sendable {
    private var seen: Set<Int> = []

    // Linux's virtio_gpu makes a framebuffer at most 8192 pixels each way (XRES_MAX), the maximum xrandr shows.
    static let screenLimit = 8192

    public init() {}

    // A port that leaves is a new sight when it comes back.
    public mutating func connectionsChanged(to ports: Set<Int>) {
        seen.formIntersection(ports)
    }

    // Displays the Mac placed, which keep their places in window mode.
    public mutating func saw(_ layout: DesktopLayout) {
        seen.formUnion(layout.displays.map(\.display))
    }

    // Every display in a row from display 0 at the origin, top-aligned, and in pixels a row below where X11's screen
    // would end: for a desktop that refuses the Mac's arrangement.
    public static func rows(for layout: DesktopLayout) -> [DesktopPlace] {
        var places: [DesktopPlace] = []
        var (x, y, rowHeight) = (0, 0, 0)
        for display in layout.displays.sorted(by: { $0.display < $1.display }) {
            if layout.units == .pixels, x > 0, x + display.width > screenLimit {
                (x, y, rowHeight) = (0, y + rowHeight, 0)
            }
            places.append(DesktopPlace(display: display.display, x: x, y: y))
            x += display.width
            rowHeight = max(rowHeight, display.height)
        }
        return places
    }

    // The places to ask for, nil when the report needs none; each display is judged at its first report alone.
    public mutating func places(for layout: DesktopLayout) -> [DesktopPlace]? {
        let new = layout.displays.filter { !seen.contains($0.display) }
        seen.formUnion(new.map(\.display))
        var placed = layout.displays.filter {
            $0.display == 0 || !new.contains($0) || !Self.overlapsAnother($0, in: layout)
        }
        var places: [DesktopPlace] = []
        for display in new.sorted(by: { $0.display < $1.display })
        where display.display != 0 && Self.overlapsAnother(display, in: layout) {
            var moved = display
            (moved.x, moved.y) = Self.place(display, after: placed, others: layout.others, units: layout.units)
            placed.append(moved)
            places.append(DesktopPlace(display: display.display, x: moved.x, y: moved.y))
        }
        return places.isEmpty ? nil : places
    }

    private static func place(
        _ display: DesktopLayout.Display, after placed: [DesktopLayout.Display], others: [DesktopLayout.Area],
        units: DesktopLayout.Units
    ) -> (x: Int, y: Int) {
        let right = (placed.map(\.right) + others.map(\.right)).max() ?? 0
        let top = placed.map(\.y).min() ?? 0
        guard units == .pixels, right + display.width > screenLimit, let lastTop = placed.map(\.y).max() else {
            return (right, top)
        }
        let lastRight = placed.filter { $0.y == lastTop }.map(\.right).max() ?? right
        if lastTop != top, lastRight + display.width <= screenLimit {
            return (lastRight, lastTop)
        }
        let left = (placed.map(\.x) + others.map(\.x)).min() ?? 0
        let bottom = (placed.map(\.bottom) + others.map(\.bottom)).max() ?? 0
        return (left, bottom)
    }

    private static func overlapsAnother(_ display: DesktopLayout.Display, in layout: DesktopLayout) -> Bool {
        layout.displays.contains { $0.display != display.display && $0.overlaps(display) }
    }
}
