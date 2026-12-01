#if DEBUG
    import AppKit
    import OSMatesDomain

    // The crop and the key are the app window spike's (ADR-0202).
    public enum DisplayCut: Equatable, Sendable {
        case whole
        case crop(DisplayRect)
        case keyed
    }

    public struct ShownFrame: Sendable {
        public var frame: FrameID
        // The display's whole image, before any cut or key.
        public var image: CGImage
        // When it reaches the screen: the time the layer took it and the display link's target after it.
        public var shownAt: ContinuousClock.Instant
        public var imageTime: Duration
        public var keyingTime: Duration?
        public var isVisible: Bool
    }

    // Another view of the same display, whose pointer input reaches the guest as the machine window's does (ADR-0202).
    @MainActor
    public protocol DisplayCompanionView: HypervisorDisplayView {
        var cut: DisplayCut { get set }
        var onShown: ((ShownFrame) -> Void)? { get set }
        // The size of what the display shows, in its pixels.
        var displaySize: (width: Int, height: Int)? { get }
        func point(of pixel: DisplayPoint) -> CGPoint?
        func pixel(at point: CGPoint) -> DisplayPoint?
    }
#endif
