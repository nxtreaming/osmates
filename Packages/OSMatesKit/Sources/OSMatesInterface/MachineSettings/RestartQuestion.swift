import AppKit

// Choosing Allowed Destinations Only for a running machine on the direct path: its network turns off now, and the
// allowlist applies once OSMates restarts it, which the person chooses now or later (ADR-0086 decision 6). A sheet on
// the window that asks, Machine Settings' or the machine's, in one set of words (HIG, Alerts). Programs in it quit, so
// no button takes Return: an AppKit alert, since a SwiftUI alert's first button takes it whatever the shortcut says.
public enum RestartQuestion {
    public enum Answer: Sendable {
        case restart
        case later
        case cancel
    }

    // On `window`, else in a window of its own.
    @MainActor
    public static func ask(machine: String, on window: NSWindow?, answer: @escaping (Answer) -> Void) {
        let words = ConfirmationWords.networkRestart(machine: machine)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = words.title
        alert.informativeText = words.message
        alert.addButton(withTitle: words.action).keyEquivalent = ""
        alert.addButton(withTitle: words.alternative ?? words.action)
        alert.addButton(withTitle: String(localized: "Cancel", bundle: .module)).keyEquivalent = "\u{1b}"
        let answered = { (response: NSApplication.ModalResponse) in
            switch response {
            case .alertFirstButtonReturn: answer(.restart)
            case .alertSecondButtonReturn: answer(.later)
            default: answer(.cancel)
            }
        }
        guard let window else { return answered(alert.runModal()) }
        alert.beginSheetModal(for: window, completionHandler: answered)
    }
}
