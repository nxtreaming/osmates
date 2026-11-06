import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import QuartzCore
import os

// A child window, so that agents' screenshots, waits and frame counts leave the agent's pointer out (ADR-0085). No
// system control shows another actor's pointer, so this is the window's one drawing of its own: in the person's accent
// color, with the agent's name on a standard material, and with Reduce Motion in every motion.
@MainActor
public final class AgentPointerOverlay: AgentPointerPresenter {
    private weak var parent: NSWindow?
    private var window: NSWindow?
    private let content = AgentPointerView()
    private var area = NSRect.zero
    private var display = (width: 0, height: 0)
    private var isShown = false
    // A later cue makes an earlier generation stale.
    private var shownPixel: DisplayPoint?
    private var generation = 0
    private var dimming: Task<Void, Never>?

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "agent-pointer")

    public init(parent: NSWindow) {
        self.parent = parent
    }

    // MARK: - The window's side

    public func show(holder name: String, over area: NSRect, display: (width: Int, height: Int)) {
        content.holder = name
        place(over: area, display: display)
        guard let parent, !isShown else { return }
        isShown = true
        let window = self.window ?? Self.makeWindow()
        self.window = window
        window.contentView = content
        window.setFrame(area, display: false)
        if window.parent == nil {
            parent.addChildWindow(window, ordered: .above)
        }
        window.orderFront(nil)
    }

    public func hide() {
        guard isShown else { return }
        isShown = false
        generation += 1
        dimming?.cancel()
        shownPixel = nil
        AgentPointerView.withoutAnimation {
            content.pointerOpacity = 0
            content.hideTarget()
            content.hideElement()
        }
        content.update(pointer: nil, target: nil, element: nil)
        guard let window else { return }
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
    }

    // The window moved, resized, went full screen or shows another size: the pointer keeps its pixel.
    public func place(over area: NSRect, display: (width: Int, height: Int)) {
        guard area != self.area || display != self.display else { return }
        self.area = area
        self.display = display
        window?.setFrame(area, display: false)
        content.frame = NSRect(origin: .zero, size: area.size)
        guard let shownPixel else { return }
        AgentPointerView.withoutAnimation {
            content.pointerPosition = point(of: shownPixel)
        }
        content.update(pointer: content.pointerFrame, target: nil, element: nil)
    }

    // MARK: - The runner's side

    public nonisolated func approach(_ cue: AgentPointerCue) async {
        await present(cue)
    }

    public nonisolated func performed(_ cue: AgentPointerCue) async {
        await act(cue)
    }

    private func present(_ cue: AgentPointerCue) async {
        guard isShown else { return }
        generation += 1
        let turn = generation
        dimming?.cancel()
        display = (cue.width, cue.height)
        let destination = point(of: cue.point)
        let onScreen = isOnScreen
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        showTarget(of: cue, at: destination)
        let position = content.pointerPosition
        let distance =
            shownPixel == nil ? nil : Double(hypot(destination.x - position.x, destination.y - position.y))
        switch AgentPointerMotion.motion(
            distance: distance, reduceMotion: reduceMotion, onScreen: onScreen, animated: cue.animated)
        {
        case .jump:
            AgentPointerView.withoutAnimation {
                content.pointerPosition = destination
                content.pointerOpacity = 1
            }
        case .fade(let duration):
            AgentPointerView.withoutAnimation {
                content.pointerPosition = destination
                content.pointerOpacity = 0
            }
            await animate(duration, timing: .linear) { self.content.pointerOpacity = 1 }
        case .glide(let duration):
            AgentPointerView.withoutAnimation { content.pointerOpacity = 1 }
            await animate(duration, timing: .easeOut) { self.content.pointerPosition = destination }
        }
        shownPixel = cue.point
        content.update(
            pointer: content.pointerFrame, target: cue.isElement ? nil : content.targetFrame,
            element: cue.isElement ? content.elementFrame : nil, pixel: cue.point)
        // "placed" when nobody could see a motion, so that the log's order says what the person saw.
        if onScreen, cue.animated {
            Self.logger.debug("arrived \(cue.point.x, privacy: .public),\(cue.point.y, privacy: .public)")
        } else {
            Self.logger.debug("placed \(cue.point.x, privacy: .public),\(cue.point.y, privacy: .public)")
        }
        let rest = AgentPointerMotion.rest(for: cue, onScreen: onScreen)
        if rest > .zero {
            try? await Task.sleep(for: rest)
        }
        Self.logger.debug("released \(cue.point.x, privacy: .public),\(cue.point.y, privacy: .public)")
        if turn == generation {
            dimAtRest(turn)
        }
    }

    // A press pulses the ring once, a drag follows its path; then the target goes.
    private func act(_ cue: AgentPointerCue) async {
        guard isShown else { return }
        let turn = generation
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        switch cue.kind {
        case .press:
            content.pulseTarget(reduceMotion: reduceMotion)
        case .drag(let path):
            for point in path.dropFirst() {
                guard turn == generation, isShown else { return }
                let next = self.point(of: point)
                await animate(AgentPointerMotion.dragSegment(reduceMotion: reduceMotion), timing: .linear) {
                    self.content.pointerPosition = next
                }
                shownPixel = point
            }
            AgentPointerView.withoutAnimation { content.hideTarget() }
        case .element:
            try? await Task.sleep(for: .milliseconds(600))
            guard turn == generation else { return }
            AgentPointerView.withoutAnimation { content.hideElement() }
        case .move, .release, .scroll:
            AgentPointerView.withoutAnimation { content.hideTarget() }
        }
        if turn == generation {
            content.update(pointer: content.pointerFrame, target: nil, element: nil)
        }
    }

    // At rest the pointer dims, so that the guest's own shows through.
    private func dimAtRest(_ turn: Int) {
        dimming = Task { [weak self] in
            try? await Task.sleep(for: AgentPointerMotion.dimsAfter)
            guard let self, !Task.isCancelled, turn == self.generation else { return }
            await self.animate(.milliseconds(300), timing: .linear) {
                self.content.pointerOpacity = Float(AgentPointerMotion.dimmedOpacity)
            }
        }
    }

    private func showTarget(of cue: AgentPointerCue, at destination: CGPoint) {
        AgentPointerView.withoutAnimation {
            if case .element(let box) = cue.kind {
                content.hideTarget()
                let corner = point(of: DisplayPoint(x: box.x, y: box.y + box.height - 1))
                let opposite = point(of: DisplayPoint(x: box.x + box.width - 1, y: box.y))
                content.showElement(
                    CGRect(
                        x: corner.x, y: corner.y, width: max(4, opposite.x - corner.x),
                        height: max(4, opposite.y - corner.y)))
            } else {
                content.hideElement()
                content.showTarget(at: destination)
            }
        }
    }

    private func point(of pixel: DisplayPoint) -> CGPoint {
        DisplayLayout.point(
            ofPixel: pixel, width: display.width, height: display.height, in: content.bounds,
            backingScale: parent?.backingScaleFactor ?? 2)
    }

    // A locked screen or a sleeping display leaves the window occluded.
    private var isOnScreen: Bool {
        guard let parent else { return false }
        return parent.isVisible && !parent.isMiniaturized && parent.occlusionState.contains(.visible)
    }

    // Ends at once when its task is cancelled, with the pointer where the animation was going.
    private func animate(_ duration: Duration, timing: CAMediaTimingFunctionName, _ change: @escaping () -> Void)
        async
    {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        guard seconds > 0 else {
            AgentPointerView.withoutAnimation(change)
            return
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = seconds
                    context.timingFunction = CAMediaTimingFunction(name: timing)
                    context.allowsImplicitAnimation = true
                    CATransaction.setAnimationDuration(seconds)
                    CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: timing))
                    change()
                } completionHandler: {
                    continuation.resume()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.content.stopAnimations() }
        }
    }

    private static func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenAuxiliary, .transient]
        return window
    }
}

extension AgentPointerCue {
    fileprivate var isElement: Bool {
        if case .element = kind { true } else { false }
    }
}

// The arrow, the agent's name, the target ring and a guest element's outline, which VoiceOver and the UI tests reach
// as images. The name truncates within a third of the display's width.
@MainActor
final class AgentPointerView: NSView {
    var holder = "" {
        didSet {
            name.stringValue = holder
            layoutTag()
        }
    }
    private let pointer = CALayer()
    private let arrow = CAShapeLayer()
    private let target = CAShapeLayer()
    private let element = CAShapeLayer()
    private let nameTag = NSVisualEffectView()
    private let name = NSTextField(labelWithString: "")
    private let pointerElement = NSAccessibilityElement()
    private let targetElement = NSAccessibilityElement()
    private let elementElement = NSAccessibilityElement()
    private var shown: [NSAccessibilityElement] = []

    private static let scale: CGFloat = 1.5
    private static let ringDiameter: CGFloat = 24

    override init(frame: NSRect) {
        super.init(frame: frame)
        build()
        // The person's accent color, also after they change it.
        NotificationCenter.default.addObserver(
            self, selector: #selector(systemColorsChanged), name: NSColor.systemColorsDidChangeNotification,
            object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    override var isFlipped: Bool { false }

    // MARK: - Drawing

    private func build() {
        wantsLayer = true
        guard let root = layer else { return }
        let s = Self.scale
        // The classic arrow, its tip at the layer's origin, which is the pointer's position.
        let shape = CGMutablePath()
        let points: [(CGFloat, CGFloat)] = [(0, 0), (0, -17), (4, -13), (7, -20), (9.5, -19), (6.5, -12), (12, -12)]
        shape.move(to: CGPoint(x: points[0].0 * s, y: points[0].1 * s))
        for (x, y) in points.dropFirst() {
            shape.addLine(to: CGPoint(x: x * s, y: y * s))
        }
        shape.closeSubpath()
        arrow.path = shape
        arrow.lineWidth = 1.5
        arrow.lineJoin = .round
        pointer.addSublayer(arrow)
        pointer.bounds = .zero
        pointer.opacity = 0
        let ring = Self.ringDiameter
        target.bounds = CGRect(x: 0, y: 0, width: ring, height: ring)
        target.path = CGPath(ellipseIn: target.bounds.insetBy(dx: 1, dy: 1), transform: nil)
        target.fillColor = nil
        target.lineWidth = 2
        target.opacity = 0
        element.fillColor = nil
        element.lineWidth = 2
        element.lineDashPattern = [5, 3]
        element.opacity = 0
        root.addSublayer(element)
        root.addSublayer(target)
        root.addSublayer(pointer)
        name.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        name.lineBreakMode = .byTruncatingTail
        nameTag.material = .toolTip
        nameTag.blendingMode = .behindWindow
        nameTag.state = .active
        nameTag.addSubview(name)
        nameTag.alphaValue = 0
        addSubview(nameTag)
        paint()
    }

    // The accent color and white, as the window's appearance has them now.
    private func paint() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accent = NSColor.controlAccentColor.cgColor
            arrow.fillColor = accent
            arrow.strokeColor = NSColor.white.cgColor
            target.strokeColor = accent
            element.strokeColor = accent
        }
    }

    @objc private func systemColorsChanged() {
        paint()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paint()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        layoutTag()
    }

    // A capsule of the material, beside the arrow's tail.
    private func layoutTag() {
        let fitting = name.fittingSize
        let width = min(ceil(fitting.width), max(48, bounds.width / 3))
        let height = ceil(fitting.height)
        name.frame = NSRect(x: height / 2, y: 2, width: width, height: height)
        let size = NSSize(width: width + height, height: height + 4)
        nameTag.setFrameSize(size)
        nameTag.maskImage = Self.capsule(size)
        nameTag.setFrameOrigin(tagOrigin(for: pointer.position))
    }

    private func tagOrigin(for tip: CGPoint) -> CGPoint {
        CGPoint(x: tip.x + 10 * Self.scale, y: tip.y - 20 * Self.scale - nameTag.frame.height)
    }

    private static func capsule(_ size: NSSize) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
            return true
        }
    }

    // MARK: - What the overlay moves

    var pointerPosition: CGPoint {
        get { pointer.position }
        set {
            pointer.position = newValue
            nameTag.setFrameOrigin(tagOrigin(for: newValue))
        }
    }

    var pointerOpacity: Float {
        get { pointer.opacity }
        set {
            pointer.opacity = newValue
            nameTag.alphaValue = CGFloat(newValue)
        }
    }

    // The arrow, whose top left corner is its tip.
    var pointerFrame: NSRect {
        let box = arrow.path?.boundingBox ?? .zero
        return box.offsetBy(dx: pointer.position.x, dy: pointer.position.y)
    }

    var targetFrame: NSRect { target.frame }

    var elementFrame: NSRect? { element.path?.boundingBox }

    func showTarget(at point: CGPoint) {
        target.removeAllAnimations()
        target.position = point
        target.opacity = 1
    }

    func hideTarget() {
        target.opacity = 0
    }

    func showElement(_ rect: CGRect) {
        element.path = CGPath(
            roundedRect: rect.insetBy(dx: -2, dy: -2), cornerWidth: 3, cornerHeight: 3, transform: nil)
        element.opacity = 1
    }

    func hideElement() {
        element.opacity = 0
    }

    // The ring grows as it fades; with Reduce Motion it only fades.
    func pulseTarget(reduceMotion: Bool) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.25)
        if !reduceMotion {
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 1
            grow.toValue = 1.5
            target.add(grow, forKey: "pulse")
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        target.add(fade, forKey: "fade")
        target.opacity = 0
        CATransaction.commit()
    }

    func stopAnimations() {
        pointer.removeAllAnimations()
        target.removeAllAnimations()
        nameTag.layer?.removeAllAnimations()
    }

    static func withoutAnimation(_ change: () -> Void) {
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        NSAnimationContext.current.allowsImplicitAnimation = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
        NSAnimationContext.endGrouping()
    }

    // MARK: - Accessibility

    func update(
        pointer pointerFrame: NSRect?, target targetFrame: NSRect?, element elementFrame: NSRect?,
        pixel: DisplayPoint? = nil
    ) {
        var shown: [NSAccessibilityElement] = []
        if let pointerFrame {
            pointerElement.setAccessibilityRole(.image)
            pointerElement.setAccessibilityLabel(String(localized: "Pointer of “\(holder)”", bundle: .module))
            pointerElement.setAccessibilityIdentifier("agent.pointer")
            pointerElement.setAccessibilityFrameInParentSpace(pointerFrame)
            if let pixel {
                pointerElement.setAccessibilityValue("\(pixel.x), \(pixel.y)")
            }
            pointerElement.setAccessibilityParent(self)
            shown.append(pointerElement)
        }
        if let targetFrame {
            targetElement.setAccessibilityRole(.image)
            targetElement.setAccessibilityLabel(String(localized: "Target of “\(holder)”", bundle: .module))
            targetElement.setAccessibilityIdentifier("agent.target")
            targetElement.setAccessibilityFrameInParentSpace(targetFrame)
            if let pixel {
                targetElement.setAccessibilityValue("\(pixel.x), \(pixel.y)")
            }
            targetElement.setAccessibilityParent(self)
            shown.append(targetElement)
        }
        if let elementFrame {
            elementElement.setAccessibilityRole(.image)
            elementElement.setAccessibilityLabel(String(localized: "Element reported by the guest", bundle: .module))
            elementElement.setAccessibilityIdentifier("agent.element")
            elementElement.setAccessibilityFrameInParentSpace(elementFrame)
            elementElement.setAccessibilityParent(self)
            shown.append(elementElement)
        }
        self.shown = shown
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    override func isAccessibilityElement() -> Bool { false }

    override func accessibilityChildren() -> [Any]? { shown }
}
