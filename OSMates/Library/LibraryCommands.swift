import OSMatesPresentation
import SwiftUI

// What the menus act on: the library window's selection, while that window is focused.
struct LibraryFocus {
    var model: LibraryModel
    var requests: WindowRequests
    var newMachine: () -> Void
    var importMachine: () -> Void
    // Pairs with another of the person's Macs (ADR-0151 point 4).
    var connectToMac: () -> Void
}

extension FocusedValues {
    @Entry var library: LibraryFocus?
    // Focuses the search field of the window in front: the library's sidebar, Activity or Recordings.
    @Entry var find: (() -> Void)?
}

// File > New Machine… replaces New Window, Edit > Find goes to the front window's search field, and the Machine menu
// acts on the selection.
struct LibraryCommands: Commands {
    @FocusedValue(\.library) private var library
    @FocusedValue(\.find) private var find
    @Environment(\.openWindow) private var openWindow

    // A Windows machine's Start has Start with Basic Display while Option is down (ADR-0114).
    @ViewBuilder private var startButton: some View {
        let start = Button(selected?.isSuspended == true ? "Resume" : "Start") { act { await $0.start($1) } }
            .keyboardShortcut("r")
            .disabled(selected?.canStart != true)
        if selected?.system == .windows {
            start.modifierKeyAlternate(.option) {
                Button("Start with Basic Display") { act { await $0.startWithBasicDisplay($1) } }
                    .keyboardShortcut("r", modifiers: [.command, .option])
                    .disabled(selected?.canStartWithBasicDisplay != true)
            }
        } else {
            start
        }
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Machine…") { library?.newMachine() }
                .keyboardShortcut("n")
                .disabled(library == nil || library?.model.status == nil)
            Button("Import Machine…") { library?.importMachine() }
                .disabled(library == nil || library?.model.status == nil)
            Divider()
            Button("Connect to Mac…") { library?.connectToMac() }
                .disabled(library == nil || library?.model.status == nil)
        }
        CommandGroup(after: .textEditing) {
            Button("Find") { find?() }
                .keyboardShortcut("f")
                .disabled(find == nil)
        }
        CommandMenu("Machine") {
            startButton
            Button("Shut Down") { act { await $0.shutDown($1) } }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(selected?.canShutDown != true)
            Button("Restart") { act { await $0.restart($1) } }
                .disabled(selected?.canRestart != true)
            Button("Show Window") {
                if let library, let selected { Task { await library.model.showWindow(of: selected) } }
            }
            .disabled(selected?.canShowWindow != true)
            Button("Open in Terminal") { act { await $0.openSSH($1, in: .terminal) } }
                .disabled(selected?.canOpenSSH != true)
            if library?.model.hasVSCode == true {
                Button("Open in VS Code") { act { await $0.openSSH($1, in: .vsCode) } }
                    .disabled(selected?.canOpenSSH != true)
            }
            Button("Force Stop…") {
                if let library, let selected {
                    Task { await Confirmation.forceStop(selected, in: library.model) }
                }
            }
            .disabled(selected?.canForceStop != true)
            Button("Compact Disk…") {
                if let library, let selected {
                    Task { await Confirmation.compact(selected, in: library.model) }
                }
            }
            .disabled(selected?.canCompact != true)
            Button("Export Disk…") {
                if let library, let selected { ExportDiskPanel.run(for: selected, in: library.model) }
            }
            .disabled(selected?.canExport != true)
            Divider()
            // A machine's snapshots and settings are windows of their own (ADR-0079).
            Button("Take Snapshot…") {
                if let library, let selected {
                    library.requests.requestSnapshotSheet(of: selected.id)
                    openWindow(id: SnapshotsWindow.id, value: selected.id)
                }
            }
            .disabled(selected?.hasLibraryWindows != true || selected?.state == .starting)
            Button("Show Snapshots") {
                if let selected { openWindow(id: SnapshotsWindow.id, value: selected.id) }
            }
            .disabled(selected?.hasLibraryWindows != true)
            Button("Undo Agent Session…") {
                if let library, let selected, let info = library.model.selectedInfo, let snapshot = info.sessionSnapshot
                {
                    Task { await Confirmation.undoAgentSession(selected, to: snapshot, info: info, in: library.model) }
                }
            }
            .disabled(library?.model.selectedInfo?.sessionSnapshot == nil)
            Button("Machine Settings…") {
                if let selected { openWindow(id: MachineSettingsWindow.id, value: selected.id) }
            }
            .keyboardShortcut(",", modifiers: [.command, .option])
            .disabled(selected?.hasLibraryWindows != true)
            Divider()
            // The machine's agents in the Agents window, and who may use it in its Settings (ADR-0107 point 1).
            Button("Show Agent Activity") { showAgents(.activity) }
                .disabled(selected?.isCreation != false)
            Button("Show Recordings") { showAgents(.recordings) }
                .disabled(selected?.isCreation != false)
            Button("Agent Permissions…") {
                if let library, let selected {
                    library.requests.requestPane(.agents, of: selected.id)
                    openWindow(id: MachineSettingsWindow.id, value: selected.id)
                }
            }
            .disabled(selected?.hasLibraryWindows != true)
            Divider()
            Button("Delete…") {
                if let library, let selected {
                    Task { await Confirmation.delete(selected, in: library.model) }
                }
            }
            .keyboardShortcut(.delete)
            .disabled(selected?.canDelete != true)
        }
    }

    private var selected: LibraryEntry? {
        library?.model.selectedItem
    }

    private func showAgents(_ section: AgentsSection) {
        guard let library, let selected else { return }
        library.requests.requestAgents(section, machine: selected.id)
        openWindow(id: AgentsWindow.id)
    }

    private func act(_ action: @escaping (LibraryModel, LibraryEntry) async -> Void) {
        guard let library, let selected else { return }
        Task { await action(library.model, selected) }
    }
}
