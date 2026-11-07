import AppKit
import OSMatesApplication
import OSMatesInterface
import OSMatesPresentation

// The question a worker's Quit asks, or the note that a chosen suspend failed: a sheet on the machine's window, or an
// app-modal alert for a machine without one (ADR-0091).
final class QuitQuestionAlert {
    private let alert = NSAlert()
    private let ways: [QuitWay?]
    private var completion: ((QuitWay?, _ remembers: Bool) -> Void)?
    private weak var window: NSWindow?

    // Cancel is never the default. A machine that cannot suspend offers no default button and no checkbox, so that no
    // choice for the machines that can is made from it.
    init(_ question: QuitQuestion, machine: String, memory: UInt64, traits: MachineTraits, hasWindow: Bool) {
        alert.messageText = MachineText.quitTitle(question, machine: machine)
        alert.informativeText = MachineText.quitText(question, memory: memory, traits: traits, hasWindow: hasWindow)
        switch question {
        case .suspendOrShutDown:
            alert.alertStyle = .informational
            alert.addButton(withTitle: MachineAction.suspend.title)
            ways = [.suspend, .shutDown, nil]
            alert.showsSuppressionButton = true
            // AppKit's title follows the Mac's language and its identifier is its own.
            alert.suppressionButton?.setAccessibilityIdentifier("quit.doNotAskAgain")
        case .shutDown(_, let cutsPower):
            // Only the critical style looks different from the others: a caution badge, for a loss the person did not
            // ask for.
            alert.alertStyle = cutsPower ? .critical : .informational
            ways = [.shutDown, nil]
        }
        let shutDown = alert.addButton(withTitle: MachineAction.shutDown.title)
        shutDown.hasDestructiveAction = true
        shutDown.keyEquivalent = ""
        alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
        letsMacOSQuit()
    }

    // A suspend the person chose that failed, with OK alone.
    init(failure title: String, _ text: String) {
        alert.messageText = title
        alert.informativeText = text
        ways = [nil]
        letsMacOSQuit()
    }

    // Otherwise AppKit refuses every quit while the alert shows, a logout's too, without asking the delegate.
    private func letsMacOSQuit() {
        alert.window.preventsApplicationTerminationWhenModal = false
    }

    func begin(on window: NSWindow?, completion: @escaping (QuitWay?, _ remembers: Bool) -> Void) {
        self.completion = completion
        guard let window else {
            // A modal loop begun in a main-queue block holds the main actor, and the machine's reports with it.
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.completion != nil else { return }
                    self.finish(self.alert.runModal())
                }
            }
            return
        }
        self.window = window
        alert.beginSheetModal(for: window) { [weak self] response in self?.finish(response) }
    }

    // The machine ended, the worker ends or macOS's quit took over: the alert goes unanswered.
    func close() {
        completion = nil
        if let window {
            window.endSheet(alert.window)
        } else if NSApp.modalWindow === alert.window {
            NSApp.stopModal(withCode: .abort)
        }
    }

    func bringForward() {
        if window == nil {
            alert.window.orderFront(nil)
        }
    }

    private func finish(_ response: NSApplication.ModalResponse) {
        guard let completion else { return }
        self.completion = nil
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        let way = ways.indices.contains(index) ? ways[index] : nil
        completion(way, alert.suppressionButton?.state == .on)
    }
}
