import Foundation
import OSMatesDomain

// A view's reasons, worded once for the remote window, the command line and the trail. The remote window offers its
// own buttons beside them, Sign In among them, since a recovery action here would run on the viewing Mac (ADR-0174).
extension ServiceError {
    static func remoteView(_ machine: String, _ reason: RemoteViewReason) -> Explanation {
        var explanation = remoteViewWords(machine, reason)
        explanation.kind =
            reason.isTemporary ? .temporary : reason == .noDisplay || reason == .displayTooLarge ? .wrongInput : .failed
        return explanation
    }

    private static func remoteViewWords(_ machine: String, _ reason: RemoteViewReason) -> Explanation {
        switch reason {
        case .notRunning:
            Explanation(
                problem: "\(machine) isn't running, so there's nothing to view.",
                suggestion: "Start it, then open it again.")
        case .noDisplay:
            Explanation(
                problem: "\(machine) has no display, so there's nothing to view.",
                suggestion: "Give it a display in its settings, or reach it over SSH.")
        case .tooManyViews:
            Explanation(
                problem: "\(machine) is viewed from 2 places already, the most it takes.",
                suggestion: "Close one of those views, then open it again.")
        case .agentNotUp:
            Explanation(
                problem: "\(machine) shows its screen once its guest agent answers.",
                suggestion: "Wait for it to start. A machine without the agent can be viewed only on its own Mac.")
        case .agentTooOld:
            Explanation(
                problem: "\(machine)'s guest agent is too old to send its screen.",
                suggestion: "Wait a moment while it updates itself.")
        case .displayAsleep:
            Explanation(
                problem: "\(machine)'s display is asleep.", suggestion: "Click or press a key in the view to wake it.")
        case .captureSuspended:
            Explanation(
                problem: "macOS in \(machine) stopped sending its screen for now.",
                suggestion: "It comes back by itself; if it doesn't, open the machine's window on its own Mac.")
        case .screenRecordingNotAllowed:
            Explanation(
                problem: "OSMates Agent in \(machine) isn't allowed to record the screen.",
                suggestion: "In the machine's window on its own Mac, allow OSMates Agent in System Settings > "
                    + "Privacy & Security > Screen & System Audio Recording. Clones of the machine keep it.")
        case .screenRecordingToConfirm:
            Explanation(
                problem: "macOS in \(machine) asks again whether OSMates Agent may record the screen.",
                suggestion: "Answer it in the machine's window on its own Mac.")
        case .loginWindow:
            Explanation(
                problem: "\(machine) is at its login window. OSMates Agent sends the screen once someone signs in.",
                suggestion: "Sign in to view it.")
        case .locked:
            Explanation(
                problem: "\(machine)'s screen is locked, and nothing behind the lock is sent.",
                suggestion: "Sign in to view it.")
        case .loginScreen:
            Explanation(
                problem: "\(machine) shows its login screen, which isn't sent.",
                suggestion: "Restart it to sign in again.")
        case .nobodySignedIn:
            Explanation(
                problem: "Nobody is signed in to \(machine) yet.", suggestion: "It signs in by itself in a moment.")
        case .sessionInactive:
            Explanation(
                problem: "\(machine)'s desktop session isn't the active one, and nothing of it is sent.",
                suggestion: "Switch back to it in the machine's window on its own Mac.")
        case .noPortal:
            Explanation(
                problem: "\(machine)'s desktop has no screen sharing portal.",
                suggestion: "Install xdg-desktop-portal with its desktop's back end, xdg-desktop-portal-gnome or "
                    + "xdg-desktop-portal-kde, then open the view again.")
        case .portalTooOld:
            Explanation(
                problem: "\(machine)'s screen sharing portal is too old to share the screen.",
                suggestion: "Update xdg-desktop-portal in the guest, then open the view again.")
        case .noPipeWire:
            Explanation(
                problem: "\(machine)'s desktop shares its screen through PipeWire, which doesn't run or is too old.",
                suggestion: "Install pipewire in the guest, then open the view again.")
        case .consent:
            Explanation(
                problem: "\(machine)'s desktop asks whether its screen may be shared.",
                suggestion: "Answer it once in the machine's window on its own Mac and choose to remember it.")
        case .consentRefused:
            Explanation(
                problem: "Sharing \(machine)'s screen was refused in the guest.",
                suggestion: "Open the view again and allow it in the machine's window on its own Mac.")
        case .installingHelper:
            Explanation(
                problem: "OSMates is copying its screen helper into \(machine).", suggestion: "It shows in a moment.")
        case .helperInstallFailed:
            Explanation(
                problem: "OSMates couldn't put its screen helper into \(machine).",
                suggestion: "Make /usr/local/lib/osmates and /usr/local/share/applications folders root can write in "
                    + "the guest, then open the view again.")
        case .unsupportedFormat:
            Explanation(
                problem: "\(machine)'s screen uses a pixel format OSMates can't send.",
                suggestion: "Use a 32-bit color mode in the guest.")
        case .displayTooLarge:
            Explanation(
                problem: "\(machine)'s display is too large to view from another Mac.",
                suggestion: "Set it to at most 16.7 million pixels, such as 5120 x 3200.")
        case .captureFailed:
            Explanation(
                problem: "\(machine) stopped sending its screen.", suggestion: "It starts again by itself in a moment.")
        case .waylandUnsupported:
            Explanation(
                problem: "\(machine) runs a Wayland desktop, whose screen OSMates can't capture yet.",
                suggestion: "View it in its window on its own Mac, or use an X11 desktop such as Xfce.")
        }
    }
}
