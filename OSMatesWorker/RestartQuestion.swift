import AppKit

// Choosing Allowed Destinations Only for a running machine on the direct path: its network turns off now, and the
// allowlist applies once OSMates restarts it, which the person chooses now or later (ADR-0086 decision 6). A sheet on
// the machine's window (HIG, Alerts).
enum RestartQuestion {
    enum Answer {
        case restart
        case later
        case cancel
    }

    @MainActor
    static func ask(machine: String, on window: NSWindow, answer: @escaping (Answer) -> Void) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Restart “\(machine)” to limit its network?")
        alert.informativeText =
            String(
                localized:
                    "\(machine)’s network turns off now. Allowed Destinations Only takes effect when OSMates restarts \(machine); restarting from inside \(machine) does not apply it. Programs in \(machine) quit as it shuts down."
            ) + " "
            + String(
                localized:
                    "Between \(machine) and this Mac that is about a sixth of the usual speed, and downloads use more of the Mac’s processor."
            )
        alert.addButton(withTitle: String(localized: "Restart"))
        alert.addButton(withTitle: String(localized: "Restart Later"))
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { response in
            switch response {
            case .alertFirstButtonReturn: answer(.restart)
            case .alertSecondButtonReturn: answer(.later)
            default: answer(.cancel)
            }
        }
    }
}
