import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface

// The agent's pointer over the window of the display each cue names, display 0's for a display without one (ADR-0085,
// ADR-0226).
final class AgentPointerOverlays: AgentPointerPresenter, @unchecked Sendable {
    @MainActor private var overlays: [Int: AgentPointerOverlay] = [:]

    @MainActor func set(_ overlay: AgentPointerOverlay, for display: Int) {
        overlays[display] = overlay
    }

    func approach(_ cue: AgentPointerCue) async {
        guard let overlay = await overlay(for: cue) else { return }
        await overlay.approach(cue)
    }

    func performed(_ cue: AgentPointerCue) async {
        guard let overlay = await overlay(for: cue) else { return }
        await overlay.performed(cue)
    }

    @MainActor private func overlay(for cue: AgentPointerCue) -> AgentPointerOverlay? {
        overlays[cue.point.display] ?? overlays[0]
    }
}
