import AppKit
import OSMatesDomain

// One alert for the library, the machine window and Machine Settings (ADR-0243).
public enum IsolateQuestion {
    // On `window`, else in a window of its own; nil is Cancel.
    @MainActor
    public static func ask(
        machine: String, mode: EgressMode, on window: NSWindow?, answer: @escaping (IsolationNetwork?) -> Void
    ) {
        let words = ConfirmationWords.isolate(machine: machine, mayKeepAllowlist: mode == .allowlist)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = words.title
        alert.informativeText = words.message
        alert.addButton(withTitle: words.action)
        if let alternative = words.alternative {
            alert.addButton(withTitle: alternative)
        }
        alert.addButton(withTitle: String(localized: "Cancel", bundle: .module)).keyEquivalent = "\u{1b}"
        let keeps = words.alternative != nil
        let answered = { (response: NSApplication.ModalResponse) in
            switch response {
            case .alertFirstButtonReturn: answer(.blocked)
            case .alertSecondButtonReturn where keeps: answer(.keepAllowlist)
            default: answer(nil)
            }
        }
        guard let window else { return answered(alert.runModal()) }
        alert.beginSheetModal(for: window, completionHandler: answered)
    }
}
