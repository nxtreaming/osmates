import AppKit
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import SwiftUI

struct LibraryFocus {
    var model: LibraryModel
    var navigation: LibraryNavigation
    var handlers: LibraryHandlers
    var newMachine: () -> Void
    var open: () -> Void
}

extension FocusedValues {
    @Entry var library: LibraryFocus?
}

// Disabled rather than hidden without a selection (ADR-0155).
struct LibraryCommands: Commands {
    @FocusedValue(\.library) private var library
    @FocusedBinding(\.sidebarVisibility) private var sidebar
    @FocusedValue(\.find) private var find
    @FocusedValue(\.remoteMachine) private var remoteMachine

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(LibraryWords.newMachine) { library?.newMachine() }
                .keyboardShortcut("n")
                .disabled(library?.handlers.isAvailable != true)
            Button(LibraryWords.open) { library?.open() }
                .keyboardShortcut("o")
                .disabled(library?.handlers.isAvailable != true)
        }
        CommandGroup(after: .textEditing) {
            Button("Find") { find?() }
                .keyboardShortcut("f")
                .disabled(find == nil)
        }
        CommandGroup(before: .sidebar) {
            Button(LibraryWords.overview) { library?.navigation.machineView = .overview }
                .keyboardShortcut("1")
                .disabled(selected == nil)
            Button(LibraryWords.snapshots) { library?.navigation.machineView = .snapshots }
                .keyboardShortcut("2")
                .disabled(selected?.actions.allows(.showSnapshots) != true)
            Divider()
            Button(isSidebarShown ? String(localized: "Hide Sidebar") : String(localized: "Show Sidebar")) {
                sidebar = isSidebarShown ? .detailOnly : .all
            }
            .keyboardShortcut("s", modifiers: [.command, .control])
            .disabled(sidebar == nil)
        }
        // A paired Mac's machine window in front has the menu to itself (ADR-0174).
        CommandMenu("Machine") {
            if let remoteMachine {
                RemoteMachineMenuItems(model: remoteMachine)
            } else {
                MachineActionItems(selected, in: .machineMenu)
                    .environment(\.libraryHandlers, library?.handlers ?? LibraryHandlers(isAvailable: false))
            }
        }
    }

    private var selected: LibraryEntry? {
        library?.model.selectedItem
    }

    private var isSidebarShown: Bool {
        sidebar.map { $0 != .detailOnly } ?? false
    }
}

@MainActor
struct LibraryPerformer {
    let model: LibraryModel
    let navigation: LibraryNavigation
    let requests: WindowRequests
    let openWindow: OpenWindowAction

    // The engine allows them; the app also needs VS Code and ssh by name, whose Include VS Code reads, for one, and
    // the file the creation lost for the other.
    static func offers(_ action: MachineAction, _ entry: LibraryEntry, in model: LibraryModel) -> Bool {
        switch action {
        case .openVSCode: model.hasVSCode && model.isSSHConfigured
        case .resumeCreation: !entry.needsInstallationFile
        case .showInFinder: entry.bundle != nil
        default: true
        }
    }

    func perform(_ action: MachineAction, on entry: LibraryEntry) {
        switch action {
        case .start, .startWithBasicDisplay, .startInRecovery, .resume, .pause, .suspend, .shutDown, .restart,
            .cancelStart,
            .showWindow, .openTerminal, .openVSCode, .takeControl, .resumeAgent, .endAgentSession:
            Task { await run(action, on: entry) }
        case .forceStop: Task { await Confirmation.forceStop(entry, in: model) }
        case .undoAgentSession:
            guard let info = model.selectedInfo, info.status.id == entry.id, let snapshot = info.sessionSnapshot
            else { return }
            Task { await Confirmation.undoAgentSession(entry, to: snapshot, info: info, in: model) }
        case .takeSnapshot:
            requests.requestSnapshotSheet(of: entry.id)
            navigation.show(machine: entry.id, in: .snapshots)
        case .showSnapshots: navigation.show(machine: entry.id, in: .snapshots)
        case .openSettings: openWindow(id: MachineSettingsWindow.id, value: entry.id)
        case .isolate: Confirmation.isolate(entry, in: model)
        case .insertDisc:
            DiscPanel.choose(for: entry.name, changing: entry.disc != nil) { file in
                Task { await model.insertDisc(file, into: entry) }
            }
        case .ejectDisc: Task { await model.ejectDisc(of: entry) }
        case .compactDisk: Task { await Confirmation.compact(entry, in: model) }
        case .exportDisk: ExportDiskPanel.run(for: entry, in: model)
        case .moveToVolume: requests.requestMoveSheet(of: entry.id)
        case .rename: model.beginRenaming(entry)
        case .updateMacOS: requests.requestUpdateMacOSSheet(of: entry.id)
        case .showInFinder:
            if let bundle = entry.bundle {
                NSWorkspace.shared.activateFileViewerSelecting([bundle])
            }
        case .stopCreating: Task { await Confirmation.cancel(entry, in: model) }
        case .resumeCreation: Task { await model.resume(entry) }
        case .delete: Task { await Confirmation.delete(entry, in: model) }
        case .showActivity: navigation.show(.activity, machine: entry.id)
        case .showRecordings: navigation.show(.recordings, machine: entry.id)
        case .askAgent: openWindow(id: LocalAgentWindow.machineID, value: entry.id)
        case .makeTemplate: Task { await model.makeTemplate(entry) }
        case .removeTemplate: Task { await model.removeTemplate(entry) }
        case .newFromTemplate: requests.requestCreator(template: entry.id)
        // The library is where this is.
        case .showInLibrary: break
        }
    }

    private func run(_ action: MachineAction, on entry: LibraryEntry) async {
        switch action {
        case .start: await model.start(entry)
        case .startWithBasicDisplay: await model.startWithBasicDisplay(entry)
        case .startInRecovery: await model.startInRecovery(entry)
        // A suspended machine resumes from its saved memory as a start does (ADR-0064).
        case .resume where entry.isSuspended: await model.start(entry)
        case .resume: await model.resumeMachine(entry)
        case .pause: await model.pause(entry)
        case .suspend: await model.suspend(entry)
        case .shutDown: await model.shutDown(entry)
        case .restart: await model.restart(entry)
        case .cancelStart: await model.cancelStart(entry)
        case .showWindow: await model.showWindow(of: entry)
        case .openTerminal: await model.openSSH(entry, in: .terminal)
        case .openVSCode: await model.openSSH(entry, in: .vsCode)
        case .takeControl: await model.takeControl(of: entry)
        case .resumeAgent: await model.resumeAgent(of: entry)
        case .endAgentSession: await model.endAgentSession(of: entry)
        default: break
        }
    }

    // Another app's machine too, as Import Machine… took it (ADR-0117, ADR-0122).
    static func chooseFile(_ chosen: (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.message = String(localized: "Choose an ISO or IPSW file, a disk image, or another app’s machine.")
        panel.prompt = String(localized: "Open")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        chosen(url)
    }
}
