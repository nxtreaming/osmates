import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// The question that comes first, titled with it, with why a Don't Allow from its notification was not taken; closing
// the window answers nothing, and it closes itself once no question waits. It comes forward whenever OSMates does while
// a question waits (ADR-0077 point 7, ADR-0111 point 5, ADR-0155 point 11).
struct AgentQuestionWindow: View {
    static let id = "agent-question"
    // Both this Mac's and a paired Mac's question links have it.
    static let links = "approval/"

    @Environment(AgentQuestions.self) private var questions
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openWindow) private var openWindow
    @State private var isVisible = false

    var body: some View {
        Group {
            if let current = questions.current {
                let refusal = questions.refusals[current.id]
                AgentQuestionView(current, others: questions.others, refusal: refusal) { answer in
                    try await questions.answer(current, with: answer)
                }
                .id(current.id)
                .navigationTitle(AgentQuestionView.title(of: current))
            } else {
                ContentUnavailableView(AgentWords.noQuestionsWaiting, systemImage: "checkmark.circle")
            }
        }
        // Switching to OSMates brings a waiting question in front of the app's other windows.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if questions.current != nil {
                openWindow(id: Self.id)
            }
        }
        // A minimized window shows nothing, so a new question's link brings it back.
        .trackingWindowVisibility($isVisible)
        .onChange(of: isVisible, initial: true) { questions.isOnScreen = isVisible }
        .onDisappear { questions.isOnScreen = false }
        .onChange(of: questions.current == nil, initial: true) { _, answered in
            if answered {
                dismissWindow(id: Self.id)
            }
        }
        // Otherwise SwiftUI hands a question's link to the library window, which comes forward instead.
        .handlesExternalEvents(preferring: [Self.links], allowing: [Self.links])
        .onOpenURL { url in
            if questions.open(url) {
                openWindow(id: Self.id)
            }
        }
    }
}
