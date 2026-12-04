import OSMatesDomain

// Where an agent's next pointer action goes, which the machine's window shows before the action (ADR-0085). Points are
// guest pixels of the display they name, of `width` by `height`, over whose window the pointer shows (ADR-0226).
public struct AgentPointerCue: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case move
        case press(MouseButton, count: Int)
        case release(MouseButton)
        case drag(path: [DisplayPoint])
        case scroll
        // An element the guest's accessibility tree listed, which only the guest vouches for (ADR-0058).
        case element(ElementBox)
    }

    public var point: DisplayPoint
    public var kind: Kind
    public var width: Int
    public var height: Int
    // False once the caller's time for approaches is spent: the pointer takes its place at once.
    public var animated: Bool
    // A view's pointer names it (ADR-0108, ADR-0174).
    public var epoch: DisplayEpoch?

    public init(
        point: DisplayPoint, kind: Kind, width: Int, height: Int, animated: Bool = true, epoch: DisplayEpoch? = nil
    ) {
        self.point = point
        self.kind = kind
        self.width = width
        self.height = height
        self.animated = animated
        self.epoch = epoch
    }

    // Nil for an action without points: keys, typing and pastes show nothing.
    public init?(
        action: InputAction, width: Int, height: Int, animated: Bool = true, epoch: DisplayEpoch? = nil
    ) {
        let kind: Kind
        switch action {
        case .move: kind = .move
        case .click(_, let button, let count, _): kind = .press(button, count: count)
        case .buttonDown(let button, _): kind = .press(button, count: 1)
        case .buttonUp(let button, _): kind = .release(button)
        case .drag(let path, _, _): kind = .drag(path: path)
        case .scroll: kind = .scroll
        case .press, .keyDown, .keyUp, .type, .keystrokes, .paste: return nil
        }
        guard let point = action.points.first else { return nil }
        self.init(point: point, kind: kind, width: width, height: height, animated: animated, epoch: epoch)
    }

    // The box clamped to the display, its centre the target; nil for a box wholly off it.
    public init?(
        element box: ElementBox, width: Int, height: Int, animated: Bool = true, epoch: DisplayEpoch? = nil
    ) {
        let left = max(0, box.x)
        let top = max(0, box.y)
        let right = min(width, box.x + box.width)
        let bottom = min(height, box.y + box.height)
        guard right > left, bottom > top else { return nil }
        let clamped = ElementBox(x: left, y: top, width: right - left, height: bottom - top, display: box.display)
        self.init(
            point: clamped.center, kind: .element(clamped), width: width, height: height, animated: animated,
            epoch: epoch)
    }

    public var pointAfter: DisplayPoint {
        if case .drag(let path) = kind, let end = path.last { end } else { point }
    }

    public var restsBeforeTheAction: Bool {
        switch kind {
        case .press, .drag, .element: true
        case .move, .release, .scroll: false
        }
    }
}

public protocol AgentPointerPresenter: Sendable {
    // Returns once the window shows the pointer at the cue's point, after the rest before a press; at once while nobody
    // can see the window or when the cue is not animated, and when its task is cancelled.
    func approach(_ cue: AgentPointerCue) async
    // The action goes now: a press pulses, a drag follows its path.
    func performed(_ cue: AgentPointerCue) async
}
