import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// What the extra's items ask the app for: each runs as the library's or the Agent Question window's.
public struct MenuBarHandlers {
    public var perform: @MainActor (MenuBarContent.Action, LibraryEntry) -> Void
    public var answer: @MainActor (WaitingQuestion) -> Void
    public var finishUpdate: @MainActor () -> Void
    public var showLibrary: @MainActor () -> Void

    public init(
        perform: @escaping @MainActor (MenuBarContent.Action, LibraryEntry) -> Void = { _, _ in },
        answer: @escaping @MainActor (WaitingQuestion) -> Void = { _ in },
        finishUpdate: @escaping @MainActor () -> Void = {}, showLibrary: @escaping @MainActor () -> Void = {}
    ) {
        self.perform = perform
        self.answer = answer
        self.finishUpdate = finishUpdate
        self.showLibrary = showLibrary
    }
}

// The menu bar extra's menu: the questions and the update first, the machines that run, each a submenu of its status
// lines and its actions from the engine, the library's machines to start, and Show Library (ADR-0111, ADR-0155).
// Identifiers name a machine by its ID, which a rename keeps.
public struct MenuBarMenu: View {
    private let content: MenuBarContent
    private let update: UpdateModel
    private let handlers: MenuBarHandlers

    public init(_ content: MenuBarContent, update: UpdateModel, handlers: MenuBarHandlers) {
        self.content = content
        self.update = update
        self.handlers = handlers
    }

    public var body: some View {
        if let questions = content.questions {
            Button(MenuBarWords.questions(questions)) { handlers.answer(questions.first) }
                .accessibilityIdentifier("menuBar.question")
        }
        if update.canFinish {
            Button(MenuBarWords.finishUpdating) { handlers.finishUpdate() }
                .accessibilityIdentifier("menuBar.update")
        } else if update.showsPending {
            Text(UpdateWords.title(of: update.situation))
                .accessibilityIdentifier("menuBar.update")
        }
        switch content.service {
        case .loading:
            Text(MenuBarWords.waitingForService)
                .accessibilityIdentifier("menuBar.service")
        case .unavailable:
            Text(MenuBarWords.serviceUnavailable)
                .accessibilityIdentifier("menuBar.service")
        case .ready, .updating:
            EmptyView()
        }
        if content.service == .ready {
            Section(MachineStatus.Phase.running.title()) {
                if content.running.isEmpty {
                    Text(MenuBarWords.noneRunning)
                }
                ForEach(content.running) { row in
                    MachineMenu(row: row, handlers: handlers)
                }
            }
        }
        Menu(MachineAction.start.title) {
            ForEach(content.startable) { item in
                Button {
                    handlers.perform(.start, item)
                } label: {
                    Text(verbatim: item.name)
                    Text(verbatim: item.status.phase.title(system: item.system))
                }
                .accessibilityIdentifier("menuBar.start.\(item.id)")
            }
        }
        .disabled(content.startable.isEmpty)
        .accessibilityIdentifier("menuBar.startMenu")
        Divider()
        Button(MenuBarWords.showLibrary) { handlers.showLibrary() }
            .keyboardShortcut("0")
            .accessibilityIdentifier("menuBar.showLibrary")
    }
}

// One running machine: its status lines, then its actions in the engine's groups.
private struct MachineMenu: View {
    let row: MenuBarContent.Row
    let handlers: MenuBarHandlers

    var body: some View {
        let id = row.id
        Menu {
            Text(verbatim: MenuBarWords.status(of: row.status, system: row.item.system))
                .accessibilityIdentifier("menuBar.status.\(id)")
            ForEach(row.status.overlays, id: \.self) { overlay in
                Text(verbatim: overlay.title)
                    .accessibilityIdentifier("menuBar.detail.\(id)")
            }
            if let viewed = ViewedWords.viewed(by: row.viewers) {
                Text(verbatim: viewed)
                    .accessibilityIdentifier("menuBar.viewed.\(id)")
            }
            ForEach(row.groups, id: \.self) { group in
                Divider()
                ForEach(group, id: \.self) { action in
                    Button(action.machineAction.title) { handlers.perform(action, row.item) }
                        .accessibilityIdentifier("menuBar.\(action.machineAction.rawValue).\(id)")
                }
            }
        } label: {
            Label {
                Text(verbatim: row.item.name)
            } icon: {
                Image(systemName: symbol)
            }
            .labelStyle(.titleAndIcon)
        }
        .accessibilityIdentifier("menuBar.machine.\(id)")
    }

    // A view from another device shows over a live microphone, and that over the phase.
    private var symbol: String {
        if !row.viewers.isEmpty { return ViewedWords.symbolName }
        return row.usesMicrophone ? MachineStatus.Overlay.microphone.symbolName : row.status.phase.symbolName
    }
}
