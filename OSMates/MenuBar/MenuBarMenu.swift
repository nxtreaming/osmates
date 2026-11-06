import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation
import SwiftUI

// The menu bar extra's menu: an agent's question or the update first, the machines that run, each a submenu of its
// quick actions, the library's machines to start, and Show Library (ADR-0111).
struct MenuBarMenu: View {
    @Environment(LibraryModel.self) private var library
    @Environment(ApprovalModel.self) private var approvals
    @Environment(UpdateModel.self) private var update
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let content = MenuBarContent(
            items: library.items, isLoaded: library.isLoaded, isUnreachable: library.connectionProblem != nil,
            isUpdating: library.otherBuild != nil)
        let actions = MenuBarActions(library: library, openWindow: openWindow)
        if let question = approvals.current {
            Button(questionTitle(question)) {
                AppLinkOpener.open(question.id.url, in: Bundle.main.bundleURL)
            }
            .accessibilityIdentifier("menuBar.question")
        }
        if update.canFinish {
            Button("Finish Updating OSMates…") {
                Task {
                    await actions.showLibrary()
                    update.change()
                }
            }
            .accessibilityIdentifier("menuBar.update")
        } else if update.showsPending {
            Text(UpdateText.title(of: update.situation))
                .accessibilityIdentifier("menuBar.update")
        }
        switch content.service {
        case .loading:
            Text("Waiting for the background service…")
                .accessibilityIdentifier("menuBar.service")
        case .unavailable:
            Text("OSMates can’t reach its background service")
                .accessibilityIdentifier("menuBar.service")
        case .ready, .updating:
            EmptyView()
        }
        if content.service == .ready {
            Section(MachineStatus.Phase.running.title()) {
                if content.running.isEmpty {
                    Text("No Machines Running")
                }
                ForEach(content.running) { row in
                    MachineMenu(row: row, actions: actions)
                }
            }
        }
        Menu("Start") {
            ForEach(content.startable) { item in
                Button {
                    Task { await actions.perform(.start, on: item) }
                } label: {
                    Text(verbatim: item.name)
                    Text(verbatim: item.status.phase.title(system: item.system))
                }
                .accessibilityIdentifier("menuBar.start.\(item.name)")
            }
        }
        .disabled(content.startable.isEmpty)
        .accessibilityIdentifier("menuBar.startMenu")
        Divider()
        Button("Show Library") {
            Task { await actions.showLibrary() }
        }
        .accessibilityIdentifier("menuBar.showLibrary")
    }

    private func questionTitle(_ question: ApprovalRequest) -> String {
        let count = approvals.questions.count
        return count > 1
            ? String(localized: "\(count) agents ask for permission…")
            : String(localized: "\(AgentText.name(question.client)) asks for permission…")
    }
}

// One running machine: its status, the host's hold, then its quick actions.
private struct MachineMenu: View {
    let row: MenuBarContent.Row
    let actions: MenuBarActions

    var body: some View {
        let name = row.item.name
        Menu {
            Text(CreationText.status(row.item))
                .accessibilityIdentifier("menuBar.status.\(name)")
            if row.usesMicrophone {
                Text(verbatim: MachineStatus.Overlay.microphone.title)
                    .accessibilityIdentifier("menuBar.microphone.\(name)")
            }
            if let hold = row.hostHold {
                Text(verbatim: hold)
                    .accessibilityIdentifier("menuBar.hold.\(name)")
            }
            if !row.actions.isEmpty {
                Divider()
            }
            ForEach(row.actions, id: \.self) { action in
                Button(title(of: action)) {
                    Task { await actions.perform(action, on: row.item) }
                }
                .accessibilityIdentifier("menuBar.\(identifier(of: action)).\(name)")
                if action == .showWindow || action == .openTerminal, action != row.actions.last {
                    Divider()
                }
            }
        } label: {
            Label {
                Text(verbatim: name)
            } icon: {
                Image(systemName: symbol)
            }
            .labelStyle(.titleAndIcon)
        }
        .accessibilityIdentifier("menuBar.machine.\(name)")
    }

    // The shared status symbols; a live microphone shows over the phase.
    private var symbol: String {
        row.usesMicrophone ? MachineStatus.Overlay.microphone.symbolName : row.status.phase.symbolName
    }

    private func title(of action: MenuBarContent.Action) -> String {
        switch action {
        case .showWindow: String(localized: "Show Window")
        case .openTerminal: String(localized: "Open in Terminal")
        case .takeControl: String(localized: "Take Control")
        case .resumeAgent: String(localized: "Resume Agent")
        case .pause: String(localized: "Pause")
        case .resume: String(localized: "Resume")
        case .suspend: String(localized: "Suspend")
        case .cancelStart: String(localized: "Cancel Start")
        case .shutDown: String(localized: "Shut Down")
        case .start: String(localized: "Start")
        }
    }

    private func identifier(of action: MenuBarContent.Action) -> String {
        switch action {
        case .showWindow: "showWindow"
        case .openTerminal: "openTerminal"
        case .takeControl: "takeControl"
        case .resumeAgent: "resumeAgent"
        case .pause: "pause"
        case .resume: "resume"
        case .suspend: "suspend"
        case .cancelStart: "cancelStart"
        case .shutDown: "shutDown"
        case .start: "start"
        }
    }
}
