import Foundation
import OSMatesDomain

// How an engine machine's window and its display size follow each other (ADR-0044). The window shows the display's
// pixels divided by the scale, in points. Once the window has opened, a person's resize asks for the window's size once
// it ends, and any other change of the window's bounds, as zoom and full screen make, 250 ms after it. A size the guest
// shows that passes the display rule sets the window, without a request. Nothing here touches a window: the view
// carries out what it returns.
public struct DisplayWindowSizing: Sendable {
    public struct Size: Hashable, Sendable {
        public var width: Double
        public var height: Double

        public init(width: Double, height: Double) {
            self.width = width
            self.height = height
        }
    }

    public enum Action: Hashable, Sendable {
        // Ask for a display of this many guest pixels.
        case request(width: Int, height: Int)
        // Give the window this content size in points, as a change of its own.
        case resizeWindow(Size)
    }

    public static let settleTime = Duration.milliseconds(250)
    // The largest share of the screen a new window takes.
    public static let screenShare = 0.8

    private let system: GuestOperatingSystem?
    public private(set) var scale: Int
    public private(set) var isOpen = false
    // What the display shows, or what the machine starts with until it shows something.
    private var shown: (width: Int, height: Int)
    // The window's requests the display has not shown yet, oldest first.
    private var requests: [(width: Int, height: Int)] = []
    private var isLiveResizing = false
    private var settling: (deadline: ContinuousClock.Instant, content: Size)?
    // The size the window's own change gave it, until another: AppKit reports a frame it sets more than once.
    private var ownChange: Size?

    public init(display: DisplaySpec, system: GuestOperatingSystem?) {
        self.system = system
        scale = display.scale
        shown = (display.width, display.height)
    }

    private var limits: DisplaySpec.Limits {
        DisplaySpec.limits(engine: .hypervisor, system: system, scale: scale)
    }

    // The rule's smallest display, in points: 1024 x 720 for Windows.
    public var minimumContentSize: Size {
        Size(
            width: Double(limits.widths.lowerBound) / Double(scale),
            height: Double(limits.heights.lowerBound) / Double(scale))
    }

    // A person's resize then gives widths of whole steps of the rule. AppKit takes whole increments of a point, and
    // heights have no step.
    public var resizeIncrements: Size {
        Size(width: Double(limits.step) / Double(scale), height: 1)
    }

    // The display's size in points, scaled down to fit `screen`, the content a window may have there.
    public func openingContentSize(screen: Size?) -> Size {
        let points = Size(width: Double(shown.width) / Double(scale), height: Double(shown.height) / Double(scale))
        guard let screen else { return points }
        let share = min(
            1, Self.screenShare * screen.width / points.width, Self.screenShare * screen.height / points.height)
        return Size(width: (points.width * share).rounded(), height: (points.height * share).rounded())
    }

    // The window's view is installed. It takes the display's size fitted to `screen` whatever content it was set up
    // with, as a toolbar can change that, and the display takes the fitted size.
    public mutating func opened(content: Size, screen: Size?) -> [Action] {
        guard !isOpen else { return [] }
        isOpen = true
        let display = display(for: openingContentSize(screen: screen))
        let exact = points(of: display)
        return request(display) + (Self.matches(exact, content) ? [] : [own(.resizeWindow(exact))])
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

    // The display shows this framebuffer. A GPU size of the rule that no request of the window's asked for, as one
    // from Windows' settings or `vm resize`, sets the window to it within `screen`; the ramfb leaves the window be.
    public mutating func shows(width: Int, height: Int, isGPU: Bool, content: Size, screen: Size?) -> [Action] {
        guard isGPU, limits.contains(width: width, height: height) else { return [] }
        // A request the display shows is done, and so are the ones before it; a later one is on its way.
        if let index = requests.firstIndex(where: { $0 == (width, height) }) {
            requests.removeFirst(index + 1)
            shown = (width, height)
            return []
        }
        guard shown != (width, height) else { return [] }
        shown = (width, height)
        requests = []
        return follow(content: content, screen: screen)
    }

    // A change of the scale alone keeps the pixels, so the window takes pixels divided by the new scale.
    public mutating func scaleChanged(to scale: Int, content: Size, screen: Size?) -> [Action] {
        guard scale != self.scale, DisplaySpec.scales.contains(scale) else { return [] }
        self.scale = scale
        return follow(content: content, screen: screen)
    }

    private mutating func follow(content: Size, screen: Size?) -> [Action] {
        var target = points(of: DisplaySpec(width: shown.width, height: shown.height, scale: scale))
        if let screen {
            let share = min(1, screen.width / target.width, screen.height / target.height)
            target = Size(width: (target.width * share).rounded(), height: (target.height * share).rounded())
        }
        guard !Self.matches(target, content) else { return [] }
        return [own(.resizeWindow(target))]
    }

    private func display(for content: Size) -> DisplaySpec {
        DisplaySpec.fitted(
            width: Int((content.width * Double(scale)).rounded()),
            height: Int((content.height * Double(scale)).rounded()),
            scale: scale, engine: .hypervisor, system: system)
    }

    private mutating func request(_ display: DisplaySpec) -> [Action] {
        let size = (width: display.width, height: display.height)
        guard (requests.last ?? shown) != size else { return [] }
        requests.append(size)
        return [.request(width: display.width, height: display.height)]
    }

    private func points(of display: DisplaySpec) -> Size {
        Size(width: Double(display.width) / Double(scale), height: Double(display.height) / Double(scale))
    }

    private mutating func own(_ action: Action) -> Action {
        if case .resizeWindow(let size) = action {
            ownChange = size
        }
        return action
    }

    // Window sizes are whole points of the backing store, which differ from a computed size by less than a pixel.
    private static func matches(_ one: Size, _ other: Size) -> Bool {
        abs(one.width - other.width) < 0.5 && abs(one.height - other.height) < 0.5
    }
}
