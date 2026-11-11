import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// The menu bar extra over the library's model, the questions and the update: each item does what the library and the
// Agent Question window do (ADR-0111, ADR-0155).
struct MenuBarHost: View {
    @Environment(LibraryModel.self) private var library
    @Environment(AgentQuestions.self) private var questions
    @Environment(UpdateModel.self) private var update
    @Environment(RemoteViewersModel.self) private var viewers
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let actions = MenuBarActions(library: library, questions: questions, openWindow: openWindow)
        MenuBarMenu(
            MenuBarContent(
                items: library.items, isLoaded: library.isLoaded, isUnreachable: library.connectionProblem != nil,
                isUpdating: library.otherBuild != nil, questions: questions.all, viewers: viewers.names),
            update: update,
            handlers: MenuBarHandlers(
                perform: { action, item in Task { await actions.perform(action, on: item) } },
                answer: { question in Task { await actions.answer(question) } },
                finishUpdate: {
                    Task {
                        await actions.showLibrary()
                        update.change()
                    }
                },
                showLibrary: { Task { await actions.showLibrary() } }))
    }
}
