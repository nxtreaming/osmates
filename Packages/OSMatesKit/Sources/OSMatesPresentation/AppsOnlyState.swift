import Foundation
import OSMatesApplication
import OSMatesDomain

// The apps-only view of a Windows machine on the engine (ADR-0249): each guest window in a Mac window of its own, at
// its place in the guest, and the machine window hidden. Events come in, from the agent's lists, the hosts of the app
// windows, the person and the clock; what the worker does comes out as effects. It enters once out of full screen, with
// the display sized to the screen's visible frame, at the agent's first list; the desktop shows whole over the app
// windows while it is not the person's; and it leaves when asked, when the watch fails, or when the machine stops.
public struct AppsOnlyState {
    public enum Host: Hashable, Sendable, CustomStringConvertible {
        // The worker's own app windows: apps without a launcher, or whose launcher did not answer.
        case worker
        case launcher(app: String)

        public var description: String {
            switch self {
            case .worker: "the worker"
            case .launcher(let app): "the launcher of \(app)"
            }
        }
    }

    public enum Phase: Equatable, Sendable {
        case off
        // Out of full screen first, then the display's size and the agent's first list.
        case starting
        case on
    }

    // Why the whole display shows over the app windows (ADR-0249 point 14).
    public enum Cover: Equatable, Sendable {
        case locked, prompt, signIn, silent
    }

    public enum WatchFailure: Equatable, Sendable {
        case locked, prompt, notSignedIn
        // The agent does not answer now, or its connection closed, as a protocol violation closes it; the worker
        // connects again.
        case unanswered
        case failed(String)

        public init(_ error: any Error) {
            self =
                switch error as? ServiceError {
                case .guestScreenLocked?: .locked
                case .guestPromptShows?: .prompt
                case .guestNotSignedIn?: .notSignedIn
                case .guestAgentUnavailable?, .guestAgentBusy?: .unanswered
                default: .failed(Explanation(error).description)
                }
        }
    }

    // What the view starts from: the machine, its agent and the screen it takes.
    public struct Conditions: Equatable, Sendable {
        // A Windows machine on the engine with a display.
        public var offered: Bool
        public var agentAnswers: Bool
        public var visibleFrame: MacRect
        // The machine's guest pixels a point.
        public var scale: Int
        public var isFullScreen: Bool
        public var style: ShortcutProfile?

        public init(
            offered: Bool, agentAnswers: Bool, visibleFrame: MacRect, scale: Int, isFullScreen: Bool = false,
            style: ShortcutProfile? = nil
        ) {
            self.offered = offered
            self.agentAnswers = agentAnswers
            self.visibleFrame = visibleFrame
            self.scale = scale
            self.isFullScreen = isFullScreen
            self.style = style
        }
    }

    public enum Refusal: Equatable, Sendable, CustomStringConvertible {
        case notOffered
        case noAgent
        case notSignedIn
        case screenTooSmall(width: Double, height: Double)

        public var description: String {
            switch self {
            case .notOffered: AppLaunchersError.notOnThisMachine.description
            case .noAgent: "The guest's agent does not answer, which lists the windows of its apps."
            case .notSignedIn: "Nobody is signed in to Windows."
            case .screenTooSmall(let width, let height):
                "The screen's visible area is \(Int(width)) by \(Int(height)) points, under 1,024 by 720."
            }
        }
    }

    public enum Effect: Equatable, Sendable {
        case leaveFullScreen
        // The machine window's display no longer follows it, until `releaseDisplay`.
        case holdDisplay
        case releaseDisplay
        case resizeDisplay(width: Int, height: Int, scale: Int)
        case startWatching
        case stopWatching
        case hideMachineWindow
        case showMachineWindow
        case showDesktop(MacRect)
        case hideDesktop
        // The host's whole set of app windows; the worker's own host starts with its first.
        case windows(Host, [AppWindowSpec])
        case endHost(Host, reason: String?)
        case openLauncher(app: String)
        case openApp(String)
        case arrange([UInt64])
        case act(UInt64, GuestWindowAction)
        // The worker reads the Mac's order of windows and hands it to `macOrder`.
        case readMacOrder
        case pointer(AppsOnlyPointer)
        case keys([KeyTransition])
        case keySteps(Host, serial: UInt64, menus: Bool)
        case beep(Host)
        // The host activates its own app.
        case activate(Host)
        // The first host, the active app, activates the second's app with its own activation, so nothing races.
        case yield(Host, to: Host)
        case attention(Host)
        case frames(Bool)
        // The person used an app window, which takes the machine from an agent that drives it (ADR-0085).
        case personUsed
        // The view is on or off after a request, with the reason when it did not start.
        case settled
    }

    struct HeldKeys {
        var host: Host
        var window: UInt64
        var since: ContinuousClock.Instant
        var transitions: [KeyTransition]
    }

    struct Placement {
        var frame: GuestWindowList.Frame
        var outer: GuestWindowList.Frame
    }

    static let minimumVisible = (width: 1024.0, height: 720.0)
    static let silence = Duration.seconds(5)
    static let keyHold = Duration.seconds(1)
    static let pressWait = Duration.milliseconds(250)
    static let launcherWait = Duration.seconds(2)
    static let launcherIdle = Duration.seconds(2)
    static let quitWait = Duration.seconds(10)
    static let titleBytes = 128

    public internal(set) var phase = Phase.off
    public internal(set) var cover: Cover?
    // Why the last request did not start it, or why it ended.
    public internal(set) var reason: String?
    var conditions: Conditions?
    var waitsForFullScreen = false
    public internal(set) var list: GuestWindowList?
    // The guest's foreground, from its list or the answer to a focus.
    var foreground: UInt64 = 0
    var shown: (width: Int, height: Int)?
    var requested: (width: Int, height: Int)?
    var silentAt: ContinuousClock.Instant?
    var opening: String?

    public internal(set) var reports: [Host: [UInt64: AppWindowReport]] = [:]
    var sent: [Host: [AppWindowSpec]] = [:]
    var activeHost: Host?
    var keyWindow: UInt64?
    // The host whose app window is key, whose router alone may hold keys in the guest.
    var keyHost: Host?
    var pendingFront: Set<UInt64> = []
    var placements: [UInt64: Placement] = [:]
    public internal(set) var framesOn = false

    // Apps with a launcher, connected launcher sessions, apps waiting for theirs, and apps whose launcher did not
    // answer (ADR-0249 point 13).
    public internal(set) var launcherApps: Set<String> = []
    public internal(set) var sessions: Set<String> = []
    var launcherWaits: [String: ContinuousClock.Instant] = [:]
    var fallback: Set<String> = []
    // When a session's app was first seen without windows, after it had some.
    var windowless: [String: ContinuousClock.Instant] = [:]
    var hadWindow: Set<String> = []
    var quitting: [String: ContinuousClock.Instant] = [:]

    var macHandles: [UInt64] = []
    var arranging = false
    var arrangePending = false
    var lastArrangement: (order: [UInt64], answered: UInt64?)?

    var routers: [Host: KeyRouter<UInt64>] = [:]
    var heldKeys: HeldKeys?
    var focusAsked: UInt64?
    var heldPointer: (since: ContinuousClock.Instant, inputs: [AppsOnlyPointer])?
    var pressed: [MouseButton: DisplayPoint] = [:]

    public init() {}

    public var isOn: Bool {
        phase == .on
    }

    // The Mac's numbers of the app windows the hosts reported.
    public var appWindowNumbers: Set<Int> {
        Set(reports.values.flatMap { $0.values.map(\.windowNumber) })
    }

    // What the CLI, MCP and the library show of it.
    public func state(machine: String) -> SeamlessState {
        let windows = list.map(SeamlessPolicy.shown) ?? []
        let apps = Set(windows.map { app(of: $0) })
        return SeamlessState(
            machine: machine, on: phase == .on, windows: phase == .on ? windows.count : 0,
            apps: phase == .on ? apps.count : 0, reason: phase == .on ? nil : reason)
    }

    // The guest's desktop on the Mac's screen: the display the host shows, in the screen's visible frame.
    public var layout: SeamlessLayout? {
        guard let conditions, let size = shown ?? requested else { return nil }
        let work = list.flatMap { list in list.workArea.map(list.onDisplay) }
        return SeamlessLayout(
            visibleFrame: conditions.visibleFrame, scale: conditions.scale, displayWidth: size.width,
            displayHeight: size.height, workArea: work)
    }

    // The next instant `tick` has something to do at.
    public var nextDeadline: ContinuousClock.Instant? {
        var deadlines: [ContinuousClock.Instant] = []
        if phase != .off, cover != .silent, let silentAt { deadlines.append(silentAt) }
        if let heldKeys { deadlines.append(heldKeys.since + Self.keyHold) }
        if let heldPointer { deadlines.append(heldPointer.since + Self.pressWait) }
        deadlines += launcherWaits.values
        deadlines += quitting.values
        for app in sessions where hadWindow.contains(app) {
            if let since = windowless[app] { deadlines.append(since + Self.launcherIdle) }
        }
        return deadlines.min()
    }

    // MARK: - Entering and leaving (ADR-0249 point 2)

    public static func refusal(_ conditions: Conditions) -> Refusal? {
        guard conditions.offered else { return .notOffered }
        guard conditions.agentAnswers else { return .noAgent }
        let visible = conditions.visibleFrame
        guard visible.width >= minimumVisible.width, visible.height >= minimumVisible.height else {
            return .screenTooSmall(width: visible.width, height: visible.height)
        }
        return nil
    }

    // `opening`: an app the worker opens once it is on, unless it has windows, which come to the front.
    public mutating func start(_ conditions: Conditions, opening: String? = nil, at now: ContinuousClock.Instant)
        -> [Effect]
    {
        guard phase == .off else {
            guard let opening else { return [.settled] }
            self.opening = opening
            return (phase == .on ? openIfAsked(at: now) + windowsChanged(at: now) : []) + [.settled]
        }
        if let refusal = Self.refusal(conditions) {
            reason = refusal.description
            return [.settled]
        }
        phase = .starting
        reason = nil
        self.conditions = conditions
        self.opening = opening
        routers = [:]
        guard !conditions.isFullScreen else {
            waitsForFullScreen = true
            return [.leaveFullScreen]
        }
        return begin(at: now)
    }

    public mutating func fullScreenLeft(at now: ContinuousClock.Instant) -> [Effect] {
        guard phase == .starting, waitsForFullScreen else { return [] }
        waitsForFullScreen = false
        return begin(at: now)
    }

    private mutating func begin(at now: ContinuousClock.Instant) -> [Effect] {
        guard let conditions else { return [] }
        let size = SeamlessLayout.displaySize(
            visibleWidth: conditions.visibleFrame.width, visibleHeight: conditions.visibleFrame.height,
            scale: conditions.scale)
        requested = size
        return [.holdDisplay, .resizeDisplay(width: size.width, height: size.height, scale: conditions.scale)]
            + [.startWatching]
    }

    // The person's Show Desktop, a request through osmatesd, or a failure: every app window closes and the machine
    // window shows again, its display following it. A start that did not come on never hid it.
    public mutating func leave(reason: String? = nil, showsMachineWindow: Bool = true) -> [Effect] {
        guard phase != .off else { return [] }
        let hid = phase == .on
        var effects: [Effect] = hosts.sorted { $0.description < $1.description }.map { .endHost($0, reason: reason) }
        effects += letGoOfInput()
        if cover != nil {
            effects.append(.hideDesktop)
        }
        if framesOn {
            effects.append(.frames(false))
        }
        effects += [.stopWatching, .releaseDisplay]
        if hid, showsMachineWindow {
            effects.append(.showMachineWindow)
        }
        let launchers = launcherApps
        self = AppsOnlyState()
        self.reason = reason
        launcherApps = launchers
        return effects + [.settled]
    }

    // A pause, a suspend or a stop ends it, and the launchers' sessions with it (ADR-0249 point 14).
    public mutating func machineEnded(_ reason: String, showsMachineWindow: Bool) -> [Effect] {
        leave(reason: reason, showsMachineWindow: showsMachineWindow)
    }

    // The screen's visible frame or the machine's scale changed: the display follows them.
    public mutating func screenChanged(visibleFrame: MacRect, scale: Int, at now: ContinuousClock.Instant) -> [Effect] {
        guard phase != .off, var conditions else { return [] }
        conditions.visibleFrame = visibleFrame
        conditions.scale = scale
        self.conditions = conditions
        guard !waitsForFullScreen else { return [] }
        return resizeIfNeeded() + windowsChanged(at: now) + coverMoved()
    }

    // The size of the display the host shows now, which the frames and the app windows' places are cut to.
    public mutating func displayShown(width: Int, height: Int, at now: ContinuousClock.Instant) -> [Effect] {
        guard shown.map({ $0 != (width, height) }) ?? true else { return [] }
        shown = (width, height)
        guard phase == .on else { return [] }
        return windowsChanged(at: now) + coverMoved()
    }

    // MARK: - The agent's lists (ADR-0249 points 4 and 14)

    // A watch was sent, which answers within `waiting`; past that and 5 s more the guest is silent.
    public mutating func watchStarted(waiting: Duration, at now: ContinuousClock.Instant) {
        silentAt = now + waiting + Self.silence
    }

    public mutating func listed(_ list: GuestWindowList, at now: ContinuousClock.Instant) -> [Effect] {
        guard phase != .off, !waitsForFullScreen else { return [] }
        silentAt = nil
        let first = self.list == nil
        let before = self.list?.foreground
        self.list = list
        foreground = list.foreground
        var effects: [Effect] = []
        if phase == .starting {
            phase = .on
            effects += [.hideMachineWindow, .settled]
        }
        if cover != nil {
            cover = nil
            effects.append(.hideDesktop)
        }
        effects += resizeIfNeeded()
        // A focus the worker asked shows in this list, or the guest moved on since.
        effects += followForeground(from: before, isFirst: first)
        focusAsked = nil
        effects += openIfAsked(at: now)
        effects += windowsChanged(at: now)
        effects += flushKeysIfTheyReach()
        return effects
    }

    // A watch failed: the lock screen, the elevation prompt, the sign-in screen and an agent that does not answer show
    // the desktop whole until a list comes again; nobody signed in refuses a start, but for an app a launcher opens,
    // whose machine it may have just started with its window hidden, the person signs in on the desktop shown whole;
    // any other failure ends the view with its reason. Only the machine pausing, suspending or stopping and the person
    // end it otherwise.
    public mutating func watchFailed(_ failure: WatchFailure, at now: ContinuousClock.Instant) -> [Effect] {
        guard phase != .off, !waitsForFullScreen else { return [] }
        silentAt = nil
        switch (phase, failure) {
        case (.starting, .notSignedIn) where opening == nil:
            return leave(reason: Refusal.notSignedIn.description)
        case (_, .failed(let why)):
            return leave(reason: why)
        case (_, .locked):
            return covered(.locked)
        case (_, .prompt):
            return covered(.prompt)
        case (_, .notSignedIn):
            return covered(.signIn)
        case (_, .unanswered):
            return covered(.silent)
        }
    }

    // The clock: a silent guest, keys that waited a second, a press that waited for the order, launchers that did not
    // answer, and launchers whose app has had no window for 2 s.
    public mutating func tick(at now: ContinuousClock.Instant) -> [Effect] {
        var effects: [Effect] = []
        if phase != .off, !waitsForFullScreen, cover == nil, let silentAt, now >= silentAt {
            effects += covered(.silent)
        }
        if let held = heldKeys, now >= held.since + Self.keyHold {
            heldKeys = nil
            focusAsked = nil
            effects.append(.beep(held.host))
        }
        if let held = heldPointer, now >= held.since + Self.pressWait {
            effects += flushPointer()
        }
        var expired = false
        for (app, deadline) in launcherWaits where now >= deadline {
            launcherWaits[app] = nil
            fallback.insert(app)
            expired = true
        }
        for (app, deadline) in quitting where now >= deadline {
            quitting[app] = nil
        }
        if expired || sessions.contains(where: { !hasWindows($0) }) {
            effects += windowsChanged(at: now)
        }
        return effects
    }

    private mutating func covered(_ cover: Cover) -> [Effect] {
        var effects: [Effect] = []
        if phase == .starting {
            phase = .on
            effects += [.hideMachineWindow, .settled]
        }
        guard self.cover != cover else { return effects }
        let shows = self.cover == nil
        self.cover = cover
        if shows {
            effects.append(.showDesktop(desktopFrame))
        }
        return effects
    }

    private func coverMoved() -> [Effect] {
        cover == nil ? [] : [.showDesktop(desktopFrame)]
    }

    // The whole display at the desktop's place.
    var desktopFrame: MacRect {
        guard let layout else { return conditions?.visibleFrame ?? MacRect(x: 0, y: 0, width: 0, height: 0) }
        return layout.macRect(
            of: GuestWindowList.Frame(left: 0, top: 0, right: layout.displayWidth, bottom: layout.displayHeight))
    }

    // The size whose work area is the visible frame, with the taskbar's pixels from the last list outside it.
    private mutating func resizeIfNeeded() -> [Effect] {
        guard let conditions else { return [] }
        var outside = PixelInsets.zero
        if let list, let display = list.display, let workArea = list.workArea {
            outside = PixelInsets(outside: list.onDisplay(workArea), width: display.width, height: display.height)
        }
        let size = SeamlessLayout.displaySize(
            visibleWidth: conditions.visibleFrame.width, visibleHeight: conditions.visibleFrame.height,
            scale: conditions.scale, outside: outside)
        guard requested.map({ $0 != size }) ?? true else { return [] }
        requested = size
        return [.resizeDisplay(width: size.width, height: size.height, scale: conditions.scale)]
    }

    // The app the view was asked to open: opened once its windows are known, or its windows come forward.
    private mutating func openIfAsked(at now: ContinuousClock.Instant) -> [Effect] {
        guard phase == .on, let app = opening, let list else { return [] }
        opening = nil
        let windows = SeamlessPolicy.shown(list).filter { self.app(of: $0) == app }
        guard !windows.isEmpty else { return [.openApp(app)] }
        pendingFront.formUnion(windows.filter { $0.state != .minimized }.map(\.handle))
        return []
    }
}
