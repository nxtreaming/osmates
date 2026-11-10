import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// Permissions in the library: read again while it shows and when a question comes or goes, filtered to the machine a
// window asked for, and Answer… opening the Agent Question window at that question (ADR-0155 point 11).
struct LibraryPermissions: View {
    @Environment(PermissionsModel.self) private var model
    @Environment(LibraryModel.self) private var library
    @Environment(LibraryNavigation.self) private var navigation
    @Environment(AgentQuestions.self) private var questions
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        PermissionsView(
            model: model, questions: questions.all, search: Bindable(navigation).destinationSearch,
            machines: model.machineFilter(
                library: library.items.filter { $0.isInLibrary && !$0.isCreation && !$0.isTemporary }.map {
                    (id: $0.id, name: $0.name)
                },
                temporary: Set(library.items.filter(\.isTemporary).map(\.id))),
            isInspectorShown: Bindable(navigation).isInspectorShown,
            host: PermissionsHost(
                answer: { question in
                    if questions.show(question) {
                        openWindow(id: AgentQuestionWindow.id)
                    }
                },
                chooseFolder: FolderPanel.choose, chooseProgram: ProgramPanel.choose)
        )
        .task { await model.follow() }
        // An answer from any window or Mac changes what the agents may do.
        .onChange(of: questions.all.map(\.id)) {
            Task { await model.load() }
        }
        // Machine Settings > Agents' Show Permissions for This Machine.
        .onChange(of: navigation.requests[.permissions], initial: true) {
            if case .machine(let machine) = navigation.take(.permissions) {
                model.machine = machine
            }
        }
    }
}
