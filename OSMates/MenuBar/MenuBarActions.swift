import AppKit
import OSMatesPresentation
import SwiftUI

// A window the person asked for from the menu bar: OSMates asks macOS to make it active first, which macOS may decline
// (ADR-0111).
@MainActor
enum PersonActivation {
    static let wait = Duration.seconds(1)

    // True once OSMates is active, within `wait`.
    static func activate() async -> Bool {
        guard !NSApp.isActive else { return true }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waiting = Waiting(continuation)
            waiting.observer = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { waiting.resume() }
            }
            waiting.timeout = Task {
                try? await Task.sleep(for: wait)
                waiting.resume()
            }
            NSApp.activate()
            if NSApp.isActive {
                waiting.resume()
            }
        }
        return NSApp.isActive
    }

    // Resumes once, on activation or at the wait's end, whichever comes first.
    @MainActor
    private final class Waiting {
        var observer: (any NSObjectProtocol)?
        var timeout: Task<Void, Never>?
        private var continuation: CheckedContinuation<Void, Never>?

        init(_ continuation: CheckedContinuation<Void, Never>) {
            self.continuation = continuation
        }

        func resume() {
            guard let continuation else { return }
            self.continuation = nil
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
            timeout?.cancel()
            continuation.resume()
        }
    }
}

// The menu's actions run as the library's; a new failure opens the library on its machine with the alert (ADR-0104).
@MainActor
struct MenuBarActions {
    let library: LibraryModel
    let questions: AgentQuestions
    let openWindow: OpenWindowAction

    func perform(_ action: MenuBarContent.Action, on item: LibraryEntry) async {
        if action == .showWindow || action == .takeControl {
            _ = await PersonActivation.activate()
        }
        guard await MenuBarContent.perform(action, on: item, in: library) != nil else { return }
        await showLibrary()
    }

    // This Mac's question or a paired Mac's, first in the Agent Question window (ADR-0155 point 11).
    func answer(_ question: WaitingQuestion) async {
        _ = await PersonActivation.activate()
        questions.show(question)
        openWindow(id: AgentQuestionWindow.id)
    }

    func showLibrary() async {
        _ = await PersonActivation.activate()
        openWindow(id: OSMatesApp.libraryWindow)
    }
}
