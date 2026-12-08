import Foundation
import OSMatesDomain

// Opening asks for nothing, so that a window never changes the size an agent chose (ADR-0044, ADR-0048).
public struct DisplayWindowSizing: Sendable {
    public struct Size: Hashable, Sendable {
        public var width: Double
        public var height: Double

        public init(width: Double, height: Double) {
            self.width = width
            self.height = height
        }
    }

    // Where the window's requests take their scale (ADR-0226).
    public enum Scaling: Hashable, Sendable {
        // The display's own: the first display of a machine but a Mac's, whose scale is the machine's Retina setting.
        case display
        // The window's screen's, at most `limit`: a Mac display, which macOS draws in HiDPI on a Retina screen
        // (ADR-0048), and a Linux display after the first on a desktop that scales each display, at most 1 with
        // Retina off.
        case screen(limit: Int)
        // One for every display, as an X11 desktop has.
        case fixed(Int)
    }

    public enum Action: Hashable, Sendable {
        // Ask for a display of this many guest pixels at this scale.
        case request(DisplaySpec)
        // Give the window this content size in points, as a change of its own.
        case resizeWindow(Size)
    }

    public static let settleTime = Duration.milliseconds(250)
    // The largest share of the screen a new engine window takes.
    public static let screenShare = 0.8

    private let engine: VirtualMachineEngineKind
    private let system: GuestOperatingSystem?
    public private(set) var scaling: Scaling
    public private(set) var isOpen = false
    // What the display shows: its pixels and the scale the window shows them at.
    public private(set) var shown: DisplaySpec
    // The scale of the screen the window is on, which a Mac display asks at.
    public private(set) var screenScale: Int
    // The window's requests the display has not shown yet, oldest first.
    private var requests: [DisplaySpec] = []
    private var isLiveResizing = false
    private var settling: (deadline: ContinuousClock.Instant, content: Size)?
    // The size the window's own change gave it, until another: AppKit reports a frame it sets more than once.
    private var ownChange: Size?
    // The Mac's displays are changing, outside full screen: a change of the content is theirs, not a request, and
    // whether one came (ADR-0170).
    private var screensMoving = false
    private var screensResized = false

    // Without `scaling`, a Mac display's window takes its screen's scale, and any other display its own.
    public init(
        display: DisplaySpec, engine: VirtualMachineEngineKind, system: GuestOperatingSystem?, screenScale: Int = 1,
        scaling: Scaling? = nil
    ) {
        self.engine = engine
        self.system = system
        shown = display
        self.screenScale = Self.clamped(screenScale)
        self.scaling =
            scaling
            ?? (engine == .virtualization && system == .macOS
                ? .screen(limit: DisplaySpec.scales.upperBound) : .display)
    }

    // Pixels per point of what the window asks for (ADR-0157, ADR-0226).
    public var requestScale: Int {
        switch scaling {
        case .display: shown.scale
        case .screen(let limit): min(screenScale, Self.clamped(limit))
        case .fixed(let scale): Self.clamped(scale)
        }
    }

    private static func clamped(_ scale: Int) -> Int {
        min(max(scale, DisplaySpec.scales.lowerBound), DisplaySpec.scales.upperBound)
    }

    private var limits: DisplaySpec.Limits {
        DisplaySpec.limits(engine: engine, system: system, scale: requestScale)
    }

    // The rule's smallest display, in points: 1024 x 720 for Windows.
    public var minimumContentSize: Size {
        Size(
            width: Double(limits.widths.lowerBound) / Double(requestScale),
            height: Double(limits.heights.lowerBound) / Double(requestScale))
    }

    // A person's resize then gives widths of whole steps of the rule. AppKit takes whole increments of a point, and
    // heights have no step.
    public var resizeIncrements: Size {
        Size(width: max(1, Double(limits.step) / Double(requestScale)), height: 1)
    }

    // Virtualization.framework screenshots are of the window, so its window scales down only as far as `screen` needs.
    public func openingContentSize(screen: Size?) -> Size {
        fitted(points(of: shown), into: screen, room: engine == .virtualization ? 1 : Self.screenShare)
    }

    // A window with a saved frame may fill more of its screen than a new one opens at (ADR-0245 point 8).
    public func reopeningContentSize(screen: Size?) -> Size {
        fitted(points(of: shown), into: screen)
    }

    // The window is on screen with its view installed, at its saved frame or the opening size.
    public mutating func opened() {
        isOpen = true
    }

    // The window sets its frame so that its content keeps this size, as a title bar accessory comes or goes: no
    // request follows (ADR-0077 point 12).
    public mutating func keepsContent(_ content: Size) {
        ownChange = content
    }

    public mutating func liveResizeStarted() {
        isLiveResizing = true
        settling = nil
    }

    public mutating func liveResizeEnded(content: Size) -> [Action] {
        isLiveResizing = false
        ownChange = nil
        guard isOpen else { return [] }
        return request(display(for: content))
    }

    // The window's content size changed; returns when to call `settle`, for a change no live resize made.
    public mutating func contentChanged(to content: Size, at now: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        guard isOpen, !isLiveResizing else { return nil }
        if screensMoving {
            screensResized = true
            return nil
        }
        if let expected = ownChange {
            if Self.matches(expected, content) { return nil }
            ownChange = nil
        }
        let deadline = now + Self.settleTime
        settling = (deadline, content)
        return deadline
    }

    public mutating func settle(at now: ContinuousClock.Instant) -> [Action] {
        guard let settling, now >= settling.deadline, !isLiveResizing else { return [] }
        self.settling = nil
        return request(display(for: settling.content))
    }

    // The display shows this. A request it shows is done, and so are the ones before it; a size of the rule no request
    // asked for, as one from the guest's settings or `vm resize`, sets the window to it within `screen`.
    public mutating func shows(_ display: DisplaySpec, content: Size, screen: Size?) -> [Action] {
        let scaleChanged = display.scale != shown.scale
        if let index = requests.firstIndex(where: { $0.width == display.width && $0.height == display.height }) {
            requests.removeFirst(index + 1)
            shown = display
            return scaleChanged ? follow(content: content, screen: screen) : []
        }
        guard !display.sameSize(as: shown) else {
            shown = display
            return []
        }
        shown = display
        guard
            DisplaySpec.limits(engine: engine, system: system, scale: display.scale)
                .contains(width: display.width, height: display.height)
        else { return [] }
        requests = []
        return follow(content: content, screen: screen)
    }

    // What a display after the first shows when the guest first sets it up, which the window takes as it is: it then
    // asks for its own frame's size, or opens at the display's (ADR-0226).
    public mutating func takes(_ display: DisplaySpec) {
        shown = display
        requests = []
    }

    // The content's size, as a display after the first asks when its window, which keeps its frame, first shows it.
    public mutating func ask(for content: Size) -> [Action] {
        guard isOpen, !isLiveResizing else { return [] }
        return request(display(for: content))
    }

    // A request that did not show leaves the display as it was, and the window goes back to it.
    public mutating func requestFailed(content: Size, screen: Size?) -> [Action] {
        requests = []
        return follow(content: content, screen: screen)
    }

    // The Mac's displays began to change: a display came or went, or the lid closed with another one attached. Outside
    // full screen what AppKit does to the window until they settle asks the guest for nothing; in full screen the
    // window follows its new screen and asks as any full-screen change does (ADR-0170).
    public mutating func screensChanging(isFullScreen: Bool) {
        guard isOpen, !isFullScreen else { return }
        screensMoving = true
        screensResized = false
        settling = nil
    }

    // Once they settled, a window larger than its screen, or one AppKit resized meanwhile, takes its display's size
    // fitted into the screen; the guest keeps its size, and the window scales it down.
    public mutating func screensSettled(content: Size, screen: Size?) -> [Action] {
        guard screensMoving else { return [] }
        let resized = screensResized
        screensMoving = false
        screensResized = false
        guard let screen else { return [] }
        let overflows = content.width > screen.width + 0.5 || content.height > screen.height + 0.5
        guard overflows || resized else { return [] }
        return follow(content: content, screen: screen)
    }

    // The window moved to a screen of another scale: a display that takes its screen's asks to be drawn at it.
    public mutating func screenScaleChanged(to scale: Int, content: Size) -> [Action] {
        let scale = Self.clamped(scale)
        guard scale != screenScale else { return [] }
        let before = requestScale
        screenScale = scale
        guard isOpen, requestScale != before else { return [] }
        return request(display(for: content))
    }

    // The machine's Retina setting or the desktop's way of scaling changed: a new scale asks again.
    public mutating func scalingChanged(to scaling: Scaling, content: Size) -> [Action] {
        guard scaling != self.scaling else { return [] }
        let before = requestScale
        self.scaling = scaling
        guard isOpen, requestScale != before else { return [] }
        return request(display(for: content))
    }

    private mutating func follow(content: Size, screen: Size?) -> [Action] {
        let target = fitted(points(of: shown), into: screen)
        guard !Self.matches(target, content) else { return [] }
        ownChange = target
        return [.resizeWindow(target)]
    }

    private func display(for content: Size) -> DisplaySpec {
        let scale = requestScale
        return DisplaySpec.fitted(
            width: Int((content.width * Double(scale)).rounded()),
            height: Int((content.height * Double(scale)).rounded()),
            scale: scale, engine: engine, system: system)
    }

    private mutating func request(_ display: DisplaySpec) -> [Action] {
        guard !(requests.last ?? shown).sameSize(as: display) else { return [] }
        requests.append(display)
        return [.request(display)]
    }

    private func fitted(_ size: Size, into screen: Size?, room: Double = 1) -> Size {
        guard let screen else { return size }
        let share = min(1, room * screen.width / size.width, room * screen.height / size.height)
        return Size(width: (size.width * share).rounded(), height: (size.height * share).rounded())
    }

    private func points(of display: DisplaySpec) -> Size {
        Size(
            width: Double(display.width) / Double(display.scale), height: Double(display.height) / Double(display.scale)
        )
    }

    // Window sizes are whole points of the backing store, which differ from a computed size by less than a pixel.
    private static func matches(_ one: Size, _ other: Size) -> Bool {
        abs(one.width - other.width) < 0.5 && abs(one.height - other.height) < 0.5
    }
}
