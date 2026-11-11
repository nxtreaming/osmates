import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A view, not a child window as in the machine window: agents' screenshots read the other Mac's display (ADR-0085).
struct RemoteAgentPointer: NSViewRepresentable {
    let holder: String?
    let pointer: ViewPoint?
    // In the video area's top-left points.
    let place: CGPoint?

    func makeNSView(context: Context) -> RemoteAgentPointerView {
        RemoteAgentPointerView(frame: .zero)
    }

    func updateNSView(_ view: RemoteAgentPointerView, context: Context) {
        view.show(holder: holder, pointer: pointer, at: place)
    }
}

@MainActor
final class RemoteAgentPointerView: NSView {
    private let content = AgentPointerView(frame: .zero)
    private var shown: ViewPoint?
    private var place: CGPoint?
    // A later point makes an earlier move stale.
    private var generation = 0
    private var moving: Task<Void, Never>?

    override init(frame: NSRect) {
        super.init(frame: frame)
        content.frame = bounds
        content.autoresizingMask = [.width, .height]
        addSubview(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    // The person's clicks and moves are the display's.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        keepPlace()
    }

    func show(holder: String?, pointer: ViewPoint?, at place: CGPoint?) {
        if let holder, content.holder != holder {
            content.holder = holder
        }
        guard let pointer, let place else { return hide() }
        // Each frame shown updates the window; only a new point or place moves anything.
        guard pointer != shown else {
            guard place != self.place else { return }
            self.place = place
            return keepPlace()
        }
        self.place = place
        let first = shown == nil
        shown = pointer
        generation += 1
        let turn = generation
        moving?.cancel()
        moving = Task { [weak self] in await self?.move(to: pointer, first: first, turn: turn) }
    }

    // The video moved or took another size: the pointer keeps its pixel.
    private func keepPlace() {
        guard let shown, let place else { return }
        AgentPointerView.withoutAnimation { content.pointerPosition = position(of: place) }
        content.update(pointer: content.pointerFrame, target: nil, element: nil, pixel: shown.displayPoint)
    }

    private func move(to pointer: ViewPoint, first: Bool, turn: Int) async {
        guard let place else { return }
        let destination = position(of: place)
        let from = content.pointerPosition
        let distance = first ? nil : Double(hypot(destination.x - from.x, destination.y - from.y))
        switch AgentPointerMotion.motion(
            distance: distance, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            onScreen: isOnScreen, animated: true)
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
            await content.animate(duration, timing: .linear) { self.content.pointerOpacity = 1 }
        case .glide(let duration):
            AgentPointerView.withoutAnimation { content.pointerOpacity = 1 }
            await content.animate(duration, timing: .easeOut) { self.content.pointerPosition = destination }
        }
        guard turn == generation else { return }
        content.update(pointer: content.pointerFrame, target: nil, element: nil, pixel: pointer.displayPoint)
        // At rest the pointer dims, so that the guest's own shows through.
        try? await Task.sleep(for: AgentPointerMotion.dimsAfter)
        guard turn == generation, !Task.isCancelled else { return }
        await content.animate(.milliseconds(300), timing: .linear) {
            self.content.pointerOpacity = Float(AgentPointerMotion.dimmedOpacity)
        }
    }

    private func hide() {
        place = nil
        guard shown != nil else { return }
        shown = nil
        generation += 1
        moving?.cancel()
        moving = nil
        AgentPointerView.withoutAnimation { content.pointerOpacity = 0 }
        content.update(pointer: nil, target: nil, element: nil)
    }

    // The pointer view's own points run from the bottom left.
    private func position(of place: CGPoint) -> CGPoint {
        CGPoint(x: place.x, y: bounds.height - place.y)
    }

    private var isOnScreen: Bool {
        guard let window else { return false }
        return window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
    }
}
