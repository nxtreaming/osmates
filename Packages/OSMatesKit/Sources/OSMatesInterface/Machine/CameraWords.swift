import Foundation
import OSMatesDomain

// What the Mac's camera does for a machine's camera (ADR-0198). The window's Camera menu and the Devices pane say it
// alike.
public enum CameraWords {
    public static func line(_ report: CameraReport) -> String {
        line(report.state, device: report.device)
    }

    public static func line(_ state: CameraState, device: String?) -> String {
        switch state {
        case .off: String(localized: "The machine has no camera", bundle: .module)
        case .idle: String(localized: "The machine sees the Mac’s camera when it uses its camera", bundle: .module)
        case .asking: String(localized: "Waiting for your answer to macOS", bundle: .module)
        case .denied:
            String(
                localized: "macOS denied the camera: allow OSMates in System Settings > Privacy & Security > Camera",
                bundle: .module)
        case .live:
            device.map { String(localized: "The machine sees \($0)", bundle: .module) }
                ?? String(localized: "The machine sees the Mac’s camera", bundle: .module)
        case .heldForAgent:
            String(localized: "Held while an agent drives the machine: the machine sees black", bundle: .module)
        case .unavailable: String(localized: "The Mac’s camera did not start", bundle: .module)
        }
    }

    // The window's camera item: a camera, filled while the Mac's camera is live, slashed while the machine sees black.
    public static func symbol(_ state: CameraState?) -> String {
        switch state {
        case .live: "video.fill"
        case .asking, .denied, .heldForAgent, .unavailable: "video.slash"
        case .idle, .off, nil: "video"
        }
    }
}
