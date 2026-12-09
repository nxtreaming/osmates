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
        case .encoderUnavailable:
            Explanation(
                problem: "The Mac \(machine) runs on couldn't start a video encoder for this view.",
                suggestion: "Open the view again. If it still fails, restart that Mac.")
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
        case .consent:
            Explanation(
                problem: "\(machine) asks on its own screen whether OSMates Agent may share it.",
                suggestion: "Allow it once in the machine's window on its own Mac, with the option to remember it on.")
        case .consentRefused:
            Explanation(
                problem: "Sharing \(machine)'s screen was declined or stopped in the guest.",
                suggestion: "Open the view again to ask again.")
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
                problem: "\(machine) runs a Wayland desktop without a screen sharing portal OSMates can use.",
                suggestion: "Install xdg-desktop-portal with the desktop's back end in the guest, such as "
                    + "xdg-desktop-portal-gnome or xdg-desktop-portal-kde, or view it in its window on its own Mac.")
        }
    }
}
