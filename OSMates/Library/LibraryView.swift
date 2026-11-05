import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import os

// The library window: machines and creations in the sidebar, the selected one in the detail (ADR-0047).
struct LibraryView: View {
    @Environment(LibraryModel.self) private var model
    @Environment(ServiceRegistration.self) private var registration
    @Environment(WelcomeModel.self) private var welcome
    @Environment(WindowRequests.self) private var requests
    @Environment(ApprovalModel.self) private var approvals
    @Environment(RemoteMacsModel.self) private var remoteMacs
    @Environment(UpdateModel.self) private var update
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openURL
    @Environment(\.diagnostics) private var diagnosticsFactory
    @Environment(\.scenePhase) private var scenePhase
    @SceneStorage("library.selection") private var storedSelection = ""
    @State private var showsCreator = false
    @State private var importing = false
    @State private var connectingToMac = false
    @State private var diagnostics: DiagnosticsModel?
    // The sheet that takes the welcome's place once it has gone: one sheet at a time (ADR-0106).
    @State private var afterWelcome: AfterWelcome?
    // Only a welcome on screen calls welcomeDismissed; one about to show just yields.
    @State private var welcomeOnScreen = false
    @State private var isDropTargeted = false
    @FocusState private var searchFocused: Bool

    private enum AfterWelcome {
        case creator, diagnostics
    }

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(selection: $model.selection) {
                Section("Machines") {
                    ForEach(model.filteredItems(statusText: CreationText.status)) { item in
                        MachineRow(item: item)
                            .tag(item.id)
                    }
                }
                RemoteMacsSection()
            }
            .contextMenu(forSelectionType: VirtualMachineID.self) { ids in
                if let id = ids.first, let item = model.item(id) {
                    ItemActions(item: item)
                }
            } primaryAction: { ids in
                guard let id = ids.first, let item = model.item(id) else { return }
                Task { await model.performPrimaryAction(on: item) }
            }
            .searchable(text: $model.searchText, placement: .sidebar, prompt: Text("Search"))
            .searchFocused($searchFocused)
            .navigationSplitViewColumnWidth(min: 240, ideal: 280)
            .accessibilityIdentifier("library.sidebar")
            // A bar, so that rows scrolling under it fade as under the toolbar.
            .safeAreaBar(edge: .bottom, spacing: 0) {
                if BetaFooter.isShown {
                    BetaFooter()
                }
            }
        } detail: {
            detail
        }
        // A file dropped anywhere on the window goes where an opened one goes (ADR-0122).
        .dropDestination(for: URL.self, isEnabled: model.status != nil) { urls, _ in
            #if DEBUG
                DropLog.took(urls, at: "library")
            #endif
            if let url = urls.first(where: \.isFileURL) {
                open(url)
            }
        }
        .dropConfiguration { _ in .oneFile }
        .onDropSessionUpdated { session in
            isDropTargeted = [.entering, .active].contains(session.phase)
        }
        .overlay {
            if isDropTargeted {
                ConcentricRectangle()
                    .stroke(.tint, lineWidth: 3)
                    .padding(1.5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityDropPoint(.center, description: Text("Create a machine from this file"))
        .toolbar { toolbar }
        // The creator sheet's 600 points fit below the toolbar.
        .frame(minWidth: 720, minHeight: 680)
        .sheet(isPresented: $showsCreator, onDismiss: creatorDismissed) {
            MachineCreatorSheet(importing: importing)
        }
        .sheet(item: $model.sshSetupRequest) { _ in
            SSHIncludeSheet()
        }
        .sheet(isPresented: $connectingToMac) {
            ConnectToMacSheet()
        }
        .sheet(isPresented: Binding(get: { update.isSheetShown }, set: { if !$0 { update.later() } })) {
            UpdateSheet()
        }
        .sheet(isPresented: Binding(get: { diagnostics != nil }, set: { if !$0 { diagnostics = nil } })) {
            if let diagnostics {
                DiagnosticsSheet(model: diagnostics)
            }
        }
        // The welcome yields to every other sheet and comes back after them (ADR-0106).
        .sheet(isPresented: welcomePresented, onDismiss: welcomeDismissed) {
            WelcomeSheet { leaveWelcome(for: .creator) }
                .onAppear { welcomeOnScreen = true }
        }
        // Help > Collect Diagnostics…, with the selected machine (ADR-0100 point 14), once the welcome has gone.
        .onChange(of: requests.diagnostics, initial: true) { _, asked in
            guard asked else { return }
            if welcomeShows {
                leaveWelcome(for: .diagnostics)
            } else {
                openDiagnostics()
            }
        }
        .onChange(of: requests.welcome, initial: true) { _, asked in
            if asked, requests.takeWelcome() {
                welcome.reopen()
            }
        }
        // An open creator takes the file itself, or the library opens a new one once it has gone.
        .onChange(of: fileWaits, initial: true) { _, waits in
            if waits, !showsCreator {
                openCreatorForFile()
            }
        }
        // OK first and the default; an action is never the default, and a destructive one asks again (ADR-0104).
        .alert(
            isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } }),
            error: model.failure.map { $0.recoverable(title: title(of: $0)) }
        ) { [failure = model.failure] recoverable in
            Button("OK", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
            ForEach(recoverable.actions, id: \.self) { action in
                Button(
                    RecoveryText.title(of: action, needsFile: needsFile(action)),
                    role: action.isDestructive ? .destructive : nil
                ) {
                    perform(action, for: failure)
                }
                .accessibilityIdentifier(RecoveryText.identifier(of: action))
            }
        } message: { recoverable in
            Text(recoverable.recoverySuggestion ?? "")
        }
        .focusedSceneValue(
            \.library,
            LibraryFocus(
                model: model, requests: requests, newMachine: newMachine, importMachine: importMachine,
                connectToMac: { connectingToMac = true })
        )
        .focusedSceneValue(\.find, { searchFocused = true })
        .onOpenURL { open($0) }
        // A deleted machine's Settings window forgets its last pane (ADR-0079).
        .onChange(of: model.items.map(\.id)) { _, ids in
            if model.isLoaded {
                MachineSettingsMemory().forget(besides: Set(ids))
            }
        }
        // The first run registers osmatesd before the update reads it, which then finds this build recorded
        // (ADR-0106).
        .task {
            await registration.registerOnFirstRun()
            await update.check()
        }
        // The model follows osmatesd for the app's life; the window asks for what it shows. A selection made while
        // the library was closed, as a failure from the menu bar makes, outlasts the scene's (ADR-0111).
        .onAppear {
            if let selection = model.selection {
                storedSelection = selection.description
            } else {
                model.selection = VirtualMachineID(storedSelection)
            }
            model.isActive = scenePhase == .active
            model.isShown = true
        }
        .onDisappear {
            model.isShown = false
            model.isActive = false
        }
        .onChange(of: model.selection) { _, selection in
            storedSelection = selection?.description ?? ""
        }
        .onChange(of: scenePhase) { _, phase in
            model.isActive = phase == .active
            if phase == .active {
                registration.refresh()
                Task {
                    await model.refreshThumbnails()
                    await model.refreshSSH()
                }
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if update.showsPending {
            UpdatePendingView()
        } else if !registration.isEnabled || (model.connectionProblem != nil && !model.isLoaded) {
            ServiceUnavailableView()
        } else if let item = model.selectedItem {
            if item.isCreation {
                CreationDetailView(item: item)
            } else {
                MachineDetailView(item: item)
            }
        } else if model.isLoaded, model.items.isEmpty {
            ContentUnavailableView {
                Label {
                    Text("No Machines").foregroundStyle(Color.primary)
                } icon: {
                    Image(systemName: "macwindow.on.rectangle")
                }
            } description: {
                Text("Create a machine with Linux, macOS or Windows, or drop an ISO or IPSW file here.")
                    .foregroundStyle(Color.primary)
            } actions: {
                Button("New Machine…") { showsCreator = true }
                    .accessibilityIdentifier("library.emptyNewMachine")
            }
        } else {
            ContentUnavailableView("No Machine Selected", systemImage: "sidebar.left")
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            let item = model.selectedItem
            if item?.canShutDown == true, let item {
                Button {
                    Task { await model.shutDown(item) }
                } label: {
                    Label("Shut Down", systemImage: "power")
                }
                .help(shutDownHelp(for: item))
                .accessibilityIdentifier("toolbar.shutDown")
            } else {
                Button {
                    if let item { Task { await model.start(item) } }
                } label: {
                    if item?.isSuspended == true {
                        Label("Resume", systemImage: "play.fill")
                    } else {
                        Label("Start", systemImage: "play.fill")
                    }
                }
                .disabled(item?.canStart != true)
                .help(item?.isSuspended == true ? "Resume the machine from its saved memory" : "Start the machine")
                .accessibilityIdentifier("toolbar.start")
            }
            // A headless machine has no window to show; ssh reaches it (ADR-0056).
            if let item, item.isHeadless, item.isInLibrary, !item.isCreation {
                Button {
                    Task { await model.openSSH(item, in: .terminal) }
                } label: {
                    Label("Open in Terminal", systemImage: "apple.terminal")
                }
                .disabled(!item.canOpenSSH || model.pendingSSH != nil)
                .help(
                    item.canOpenSSH
                        ? Text("Open a terminal with ssh to the machine")
                        : item.isPaused
                            ? Text("Resume the machine to reach it with ssh")
                            : Text("Start the machine to reach it with ssh")
                )
                .accessibilityIdentifier("toolbar.openTerminal")
            } else {
                Button {
                    if let item { Task { await model.showWindow(of: item) } }
                } label: {
                    Label("Show Window", systemImage: "macwindow")
                }
                .disabled(item?.canShowWindow != true)
                .help(
                    item.map { $0.hasDisplay || !$0.canShutDown } == false
                        ? Text("This machine has no display; reach it with `osmates vm exec`")
                        : Text("Bring the machine's window forward")
                )
                .accessibilityIdentifier("toolbar.showWindow")
            }
        }
        ToolbarItem(placement: .navigation) {
            Button {
                showsCreator = true
            } label: {
                Label("New Machine", systemImage: "plus")
            }
            .disabled(model.status == nil)
            .help("Create a machine")
            .accessibilityIdentifier("toolbar.newMachine")
        }
    }

    // A question's link brings it forward (ADR-0077), a paired Mac's question's that Mac's (ADR-0151 point 7), the
    // update's its sheet (ADR-0111); a machine's link only opens its window (ADR-0079), or the Agents window for it
    // (ADR-0107); a file, opened or dropped, waits for the creator (ADR-0122), another app's machine for its import
    // (ADR-0117). Anything else is dropped. A beta link's callback belongs to its web session, and its code is never
    // logged (ADR-0154).
    private func open(_ url: URL) {
        if url.isFileURL {
            requests.requestCreation(ChosenFiles.opened(url))
            return
        }
        if BetaCallback.isCallback(url) {
            return
        }
        if ApprovalID(url: url) != nil {
            approvals.open(url)
            return
        }
        if RemoteApprovalLink(url: url) != nil {
            remoteMacs.open(url)
            return
        }
        if UpdateModel.isLink(url) {
            update.change()
            return
        }
        guard let link = AppLink(url) else {
            Logger(subsystem: "com.osmates.OSMates", category: "app").notice(
                "Dropped a link the app does not take: \(url.absoluteString, privacy: .public)")
            return
        }
        switch link.destination {
        case .snapshots:
            openWindow(id: SnapshotsWindow.id, value: link.machine)
        case .settings(let pane):
            if let pane {
                requests.requestPane(pane, of: link.machine)
            }
            openWindow(id: MachineSettingsWindow.id, value: link.machine)
        case .activity:
            requests.requestAgents(.activity, machine: link.machine)
            openWindow(id: AgentsWindow.id)
        case .recordings:
            requests.requestAgents(.recordings, machine: link.machine)
            openWindow(id: AgentsWindow.id)
        }
    }

    private func shutDownHelp(for item: LibraryEntry) -> Text {
        guard item.shutDownStopsAtOnce else {
            return Text(
                "Ask the guest to shut down; it is stopped after 30 seconds, unless Windows is still working on its shutdown"
            )
        }
        return switch item.pauseReason {
        case .tpmStateUnsaved:
            Text(
                "Stop the machine: its guest waits for its TPM’s state to be saved, so it is turned off at once unless Windows is installing updates"
            )
        case .volumeFull, .volumeLow, .person, .hostAsleep, nil:
            Text(
                "Stop the machine: its guest waits for room on the Mac’s disk, so it is turned off at once unless Windows is installing updates"
            )
        }
    }

    private var blocksWelcome: Bool {
        showsCreator || afterWelcome != nil || othersBlockTheCreator
    }

    private var othersBlockTheCreator: Bool {
        model.sshSetupRequest != nil || diagnostics != nil || update.isSheetShown || update.showsPending
            || approvals.current != nil || remoteMacs.current != nil
    }

    // A file waits for the creator, which opens once osmatesd answers and no other sheet is up (ADR-0122).
    private var fileWaits: Bool {
        requests.creationFile != nil && model.status != nil && afterWelcome == nil && !othersBlockTheCreator
    }

    // The welcome yields without being marked shown, and comes back after the creator (ADR-0106 point 1).
    private func openCreatorForFile() {
        if welcomeOnScreen {
            afterWelcome = .creator
        } else {
            showsCreator = true
        }
    }

    private func creatorDismissed() {
        importing = false
        if fileWaits {
            openCreatorForFile()
        }
    }

    private var welcomeShows: Bool {
        welcome.isPresented(blocked: blocksWelcome)
    }

    // Set to false only by the person's close, Escape among them; another sheet hides it without a set.
    private var welcomePresented: Binding<Bool> {
        Binding(
            get: { welcomeShows },
            set: { shown in
                if !shown, welcomeShows {
                    welcome.close()
                }
            })
    }

    private func leaveWelcome(for next: AfterWelcome) {
        welcome.close()
        if welcomeOnScreen {
            afterWelcome = next
        } else {
            show(next)
        }
    }

    private func welcomeDismissed() {
        welcomeOnScreen = false
        if let next = afterWelcome {
            afterWelcome = nil
            show(next)
        }
    }

    private func show(_ next: AfterWelcome) {
        switch next {
        case .creator: showsCreator = true
        case .diagnostics: openDiagnostics()
        }
    }

    // New Machine… with the welcome up closes it first, and the creator opens once it has gone.
    private func newMachine() {
        if welcomeShows {
            leaveWelcome(for: .creator)
        } else {
            showsCreator = true
        }
    }

    private func importMachine() {
        importing = true
        newMachine()
    }

    private func openDiagnostics() {
        if requests.takeDiagnostics(), diagnostics == nil, let diagnosticsFactory {
            let selected = model.selectedItem.flatMap { $0.isCreation ? nil : $0.name }
            diagnostics = diagnosticsFactory.model(machine: selected)
        }
    }

    private func needsFile(_ action: RecoveryAction) -> Bool {
        model.items.first { $0.name == action.machineName }?.needsInstallationFile ?? true
    }

    private func perform(_ action: RecoveryAction, for failure: LibraryModel.Failure?) {
        LibraryActions.perform(action, for: failure, in: model, openURL: openURL)
    }

    private func title(of failure: LibraryModel.Failure) -> String {
        let name = failure.machine ?? ""
        return switch failure.action {
        case .start: String(localized: "\(name) could not start")
        case .shutDown: String(localized: "\(name) could not shut down")
        case .restart: String(localized: "\(name) could not restart")
        case .forceStop: String(localized: "\(name) could not be forced to stop")
        case .delete: String(localized: "\(name) could not be deleted")
        case .cancel: String(localized: "The creation of \(name) could not stop")
        case .resume: String(localized: "The creation of \(name) could not resume")
        case .create: String(localized: "\(name) could not be created")
        case .compact: String(localized: "The disk of \(name) could not be compacted")
        case .export: String(localized: "The disk of \(name) could not be exported")
        case .ssh: String(localized: "\(name) could not be reached with ssh")
        case .sshSetup: String(localized: "The Include could not be added to ~/.ssh/config")
        case .renewHostKey: String(localized: "The host key of \(name) changed")
        case .controlAgent: String(localized: "The agent on \(name) could not be changed")
        case .undoAgentSession: String(localized: "The agent's session on \(name) could not be undone")
        case .pause: String(localized: "\(name) could not pause")
        case .resumeMachine: String(localized: "\(name) could not resume")
        case .suspend: String(localized: "\(name) could not be suspended")
        case .disc: String(localized: "The disc of \(name) could not change")
        }
    }
}

// The actions of a machine or a creation, in its context menu.
struct ItemActions: View {
    @Environment(LibraryModel.self) private var model
    let item: LibraryEntry

    var body: some View {
        if item.canStart {
            Button(item.isSuspended ? "Resume" : "Start") { Task { await model.start(item) } }
        }
        if item.canShutDown {
            Button("Shut Down") { Task { await model.shutDown(item) } }
        }
        if item.canRestart {
            Button("Restart") { Task { await model.restart(item) } }
        }
        if item.canCancelStart {
            Button("Cancel Start") { Task { await model.cancelStart(item) } }
        }
        if item.state == .running || item.isPaused || item.canForceStop {
            Button("Show Window") { Task { await model.showWindow(of: item) } }
                .disabled(!item.canShowWindow)
        }
        if item.isInLibrary, !item.isCreation, item.state == .running || item.isPaused {
            Button("Open in Terminal") { Task { await model.openSSH(item, in: .terminal) } }
                .disabled(!item.canOpenSSH)
            if model.hasVSCode {
                Button("Open in VS Code") { Task { await model.openSSH(item, in: .vsCode) } }
                    .disabled(!item.canOpenSSH)
            }
        }
        if item.canForceStop {
            Button("Force Stop…") { Task { await Confirmation.forceStop(item, in: model) } }
        }
        if item.canCancel {
            Button("Stop Creating") { Task { await Confirmation.cancel(item, in: model) } }
        }
        if item.canResume, !item.needsInstallationFile {
            Button("Resume") { Task { await model.resume(item) } }
        }
        if item.canExport {
            Button("Export Disk…") { ExportDiskPanel.run(for: item, in: model) }
        }
        if item.canDelete {
            Divider()
            Button("Delete…") { Task { await Confirmation.delete(item, in: model) } }
        }
    }
}

// osmatesd runs as a LaunchAgent the app registers; its problems are worded as in the welcome and Settings
// (ADR-0106).
struct ServiceUnavailableView: View {
    @Environment(ServiceRegistration.self) private var registration
    @Environment(LibraryModel.self) private var model
    @Environment(WindowRequests.self) private var requests

    var body: some View {
        ContentUnavailableView {
            Label("OSMates Is Not Running", systemImage: "exclamationmark.triangle")
        } description: {
            if let explanation = registration.problem?.explanation {
                Text(verbatim: explanation.description)
            } else if !registration.isEnabled {
                Text("Register OSMates' background service, which runs your machines while this window is closed.")
            } else {
                Text(
                    model.connectionProblem.map { Explanation($0).description }
                        ?? String(localized: "The background service does not answer yet."))
            }
            if let waiting = requests.creationFile {
                Text("\(waiting.name) opens in the creator once the background service answers.")
                    .accessibilityIdentifier("library.waitingFile")
            }
        } actions: {
            if registration.problem != nil || !registration.isEnabled {
                ServiceRegistrationButtons()
            } else {
                Button("Try Again") { Task { await model.load() } }
            }
        }
    }
}
