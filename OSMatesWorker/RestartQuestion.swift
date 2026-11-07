import AppKit
import OSMatesInterface

// Choosing Allowed Destinations Only for a running machine on the direct path: its network turns off now, and the
// allowlist applies once OSMates restarts it, which the person chooses now or later (ADR-0086 decision 6). A sheet on
// the machine's window, in the words Machine Settings asks with (HIG, Alerts).
enum RestartQuestion {
    enum Answer {
        case restart
        case later
        case cancel
    }

    @MainActor
    static func ask(machine: String, on window: NSWindow, answer: @escaping (Answer) -> Void) {
        let words = ConfirmationWords.networkRestart(machine: machine)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = words.title
        alert.informativeText = words.message
        alert.addButton(withTitle: words.action)
        alert.addButton(withTitle: words.alternative ?? words.action)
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
