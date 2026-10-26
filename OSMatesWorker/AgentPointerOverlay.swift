import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import QuartzCore
import os

// A child window, so that agents' screenshots, waits and frame counts leave the agent's pointer out (ADR-0085).
@MainActor
final class AgentPointerOverlay: AgentPointerPresenter {
    private weak var parent: NSWindow?
    private var window: NSWindow?
    private let content = AgentPointerView()
    private let pointer = CALayer()
    private let arrow = CAShapeLayer()
    private let tag = CATextLayer()
    private let target = CAShapeLayer()
    private let element = CAShapeLayer()
    private var area = NSRect.zero
    private var display = (width: 0, height: 0)
    private var holder = ""
    private var isShown = false
    // A later cue makes an earlier generation stale.
    private var shownPixel: DisplayPoint?
    private var generation = 0
    private var dimming: Task<Void, Never>?

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "agent-pointer")
    private static let scale: CGFloat = 1.5
    private static let ringDiameter: CGFloat = 24

    init(parent: NSWindow) {
        self.parent = parent
        build()
    }

    // MARK: - The window's side

    func show(holder name: String, over area: NSRect, display: (width: Int, height: Int)) {
        holder = name
        tag.string = name
        layoutTag()
        place(over: area, display: display)
        content.holder = name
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

    func hide() {
        guard isShown else { return }
        isShown = false
        generation += 1
        dimming?.cancel()
        shownPixel = nil
        Self.withoutAnimation {
            pointer.opacity = 0
            target.opacity = 0
            element.opacity = 0
        }
        content.update(pointer: nil, target: nil, element: nil)
        guard let window else { return }
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
    }

    // The window moved, resized, went full screen or shows another size: the pointer keeps its pixel.
    func place(over area: NSRect, display: (width: Int, height: Int)) {
        guard area != self.area || display != self.display else { return }
        self.area = area
        self.display = display
        window?.setFrame(area, display: false)
        content.frame = NSRect(origin: .zero, size: area.size)
        guard let shownPixel else { return }
        Self.withoutAnimation {
            pointer.position = point(of: shownPixel)
        }
        content.update(pointer: pointerFrame, target: nil, element: nil)
    }

    // MARK: - The runner's side

    nonisolated func approach(_ cue: AgentPointerCue) async {
        await present(cue)
    }

    nonisolated func performed(_ cue: AgentPointerCue) async {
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
        let distance =
            shownPixel == nil
            ? nil : Double(hypot(destination.x - pointer.position.x, destination.y - pointer.position.y))
        switch AgentPointerMotion.motion(
            distance: distance, reduceMotion: reduceMotion, onScreen: onScreen, animated: cue.animated)
        {
        case .jump:
            Self.withoutAnimation {
                pointer.position = destination
                pointer.opacity = 1
            }
        case .fade(let duration):
            Self.withoutAnimation {
                pointer.position = destination
                pointer.opacity = 0
            }
            await animate(duration, timing: .linear) { self.pointer.opacity = 1 }
        case .glide(let duration):
            Self.withoutAnimation { pointer.opacity = 1 }
            await animate(duration, timing: .easeOut) { self.pointer.position = destination }
        }
        shownPixel = cue.point
        content.update(
            pointer: pointerFrame, target: cue.isElement ? nil : target.frame,
            element: cue.isElement ? element.path?.boundingBox : nil, pixel: cue.point)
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
        case .drag(let path):
            for point in path.dropFirst() {
                guard turn == generation, isShown else { return }
                let next = self.point(of: point)
                await animate(AgentPointerMotion.dragSegment, timing: .linear) { self.pointer.position = next }
                shownPixel = point
            }
            Self.withoutAnimation { target.opacity = 0 }
        case .element:
            try? await Task.sleep(for: .milliseconds(600))
            guard turn == generation else { return }
            Self.withoutAnimation { element.opacity = 0 }
        case .move, .release, .scroll:
            Self.withoutAnimation { target.opacity = 0 }
        }
        if turn == generation {
            content.update(pointer: pointerFrame, target: nil, element: nil)
        }
    }

    // At rest the pointer dims, so that the guest's own shows through.
    private func dimAtRest(_ turn: Int) {
        dimming = Task { [weak self] in
            try? await Task.sleep(for: AgentPointerMotion.dimsAfter)
            guard let self, !Task.isCancelled, turn == self.generation else { return }
            await self.animate(.milliseconds(300), timing: .linear) {
                self.pointer.opacity = Float(AgentPointerMotion.dimmedOpacity)
            }
        }
    }

    private func showTarget(of cue: AgentPointerCue, at destination: CGPoint) {
        Self.withoutAnimation {
            target.removeAllAnimations()
            if case .element(let box) = cue.kind {
                target.opacity = 0
                let corner = point(of: DisplayPoint(x: box.x, y: box.y + box.height - 1))
                let opposite = point(of: DisplayPoint(x: box.x + box.width - 1, y: box.y))
                let rect = CGRect(
                    x: corner.x, y: corner.y, width: max(4, opposite.x - corner.x),
                    height: max(4, opposite.y - corner.y)
                ).insetBy(dx: -2, dy: -2)
                element.path = CGPath(roundedRect: rect, cornerWidth: 3, cornerHeight: 3, transform: nil)
                element.opacity = 1
            } else {
                element.opacity = 0
                target.position = destination
                target.opacity = 1
            }
        }
    }

    // MARK: - Drawing

    private func build() {
        content.wantsLayer = true
        guard let root = content.layer else { return }
        let purple = Self.color(.systemPurple)
        let white = Self.color(.white)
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
        arrow.fillColor = purple
        arrow.strokeColor = white
        arrow.lineWidth = 1.5
        arrow.lineJoin = .round
        arrow.shadowColor = Self.color(.black)
        arrow.shadowOpacity = 0.35
        arrow.shadowRadius = 2
        arrow.shadowOffset = CGSize(width: 0, height: -1)
        tag.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        tag.fontSize = 11
        tag.foregroundColor = white
        tag.backgroundColor = purple
        tag.alignmentMode = .center
        tag.contentsScale = 2
        pointer.addSublayer(arrow)
        pointer.addSublayer(tag)
        pointer.bounds = .zero
        pointer.opacity = 0
        let ring = Self.ringDiameter
        target.bounds = CGRect(x: 0, y: 0, width: ring, height: ring)
        target.path = CGPath(ellipseIn: target.bounds.insetBy(dx: 1, dy: 1), transform: nil)
        target.fillColor = nil
        target.strokeColor = purple
        target.lineWidth = 2
        target.opacity = 0
        element.fillColor = nil
        element.strokeColor = purple
        element.lineWidth = 2
        element.lineDashPattern = [5, 3]
        element.opacity = 0
        root.addSublayer(element)
        root.addSublayer(target)
        root.addSublayer(pointer)
    }

    private func layoutTag() {
        let size = (holder as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium)])
        let width = ceil(size.width) + 12
        let height = ceil(size.height) + 4
        tag.frame = CGRect(x: 10 * Self.scale, y: -20 * Self.scale - height, width: width, height: height)
        tag.cornerRadius = height / 2
    }

    // The same colours in light and dark.
    private static func color(_ color: NSColor) -> CGColor {
        var resolved = color.cgColor
        NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance { resolved = color.cgColor }
        return resolved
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

    // Ends at once when its task is cancelled, with the layer where the animation was going.
    private func animate(_ duration: Duration, timing: CAMediaTimingFunctionName, _ change: @escaping () -> Void)
        async
    {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        guard seconds > 0 else {
            Self.withoutAnimation(change)
            return
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                CATransaction.begin()
                CATransaction.setAnimationDuration(seconds)
                CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: timing))
                CATransaction.setCompletionBlock { continuation.resume() }
                change()
                CATransaction.commit()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.pointer.removeAllAnimations()
                self?.target.removeAllAnimations()
            }
        }
    }

    private static func withoutAnimation(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    // The arrow, whose top left corner is its tip.
    private var pointerFrame: NSRect {
        let box = arrow.path?.boundingBox ?? .zero
        return box.offsetBy(dx: pointer.position.x, dy: pointer.position.y)
    }

    private static func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenAuxiliary, .transient]
        window.appearance = NSAppearance(named: .aqua)
        return window
    }
}

extension AgentPointerCue {
    fileprivate var isElement: Bool {
        if case .element = kind { true } else { false }
    }
}

// What VoiceOver and the UI tests reach.
@MainActor
private final class AgentPointerView: NSView {
    var holder = ""
    private let pointer = NSAccessibilityElement()
    private let target = NSAccessibilityElement()
    private let element = NSAccessibilityElement()
    private var shown: [NSAccessibilityElement] = []

    override var isFlipped: Bool { false }

    func update(
        pointer pointerFrame: NSRect?, target targetFrame: NSRect?, element elementFrame: NSRect?,
        pixel: DisplayPoint? = nil
    ) {
        var shown: [NSAccessibilityElement] = []
        if let pointerFrame {
            pointer.setAccessibilityRole(.image)
            pointer.setAccessibilityLabel(String(localized: "Pointer of “\(holder)”"))
            pointer.setAccessibilityIdentifier("agent.pointer")
            pointer.setAccessibilityFrameInParentSpace(pointerFrame)
            if let pixel {
                pointer.setAccessibilityValue("\(pixel.x), \(pixel.y)")
            }
            pointer.setAccessibilityParent(self)
            shown.append(pointer)
        }
        if let targetFrame {
            target.setAccessibilityRole(.image)
            target.setAccessibilityLabel(String(localized: "Target of “\(holder)”"))
            target.setAccessibilityIdentifier("agent.target")
            target.setAccessibilityFrameInParentSpace(targetFrame)
            if let pixel {
                target.setAccessibilityValue("\(pixel.x), \(pixel.y)")
            }
            target.setAccessibilityParent(self)
            shown.append(target)
        }
        if let elementFrame {
            element.setAccessibilityRole(.image)
            element.setAccessibilityLabel(String(localized: "Element reported by the guest"))
            element.setAccessibilityIdentifier("agent.element")
            element.setAccessibilityFrameInParentSpace(elementFrame)
            element.setAccessibilityParent(self)
            shown.append(element)
        }
        self.shown = shown
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    override func isAccessibilityElement() -> Bool { false }

    override func accessibilityChildren() -> [Any]? { shown }
}
