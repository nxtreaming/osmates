import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import os

// The library window: machines and creations in the sidebar, the selected one in the detail (ADR-0047).
struct LibraryView: View {
    @Environment(LibraryModel.self) private var model
    @Environment(BackgroundService.self) private var background
    @Environment(WindowRequests.self) private var requests
    @Environment(ApprovalModel.self) private var approvals
    @Environment(UpdateModel.self) private var update
    @Environment(LicenseModel.self) private var license
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openURL
    @Environment(\.openSettings) private var openSettings
    @Environment(\.diagnostics) private var diagnosticsFactory
    @AppStorage(SettingsPane.storageKey) private var settingsPane = SettingsPane.general
    @Environment(\.scenePhase) private var scenePhase
    @SceneStorage("library.selection") private var storedSelection = ""
    @State private var showsCreator = false
    @State private var diagnostics: DiagnosticsModel?
    @FocusState private var searchFocused: Bool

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
        .toolbar { toolbar }
        // The creator sheet's 600 points fit below the toolbar.
        .frame(minWidth: 720, minHeight: 680)
        .sheet(isPresented: $showsCreator) {
            MachineCreatorSheet()
        }
        .sheet(item: $model.sshSetupRequest) { _ in
            SSHIncludeSheet()
        }
        .sheet(isPresented: Binding(get: { update.isSheetShown }, set: { if !$0 { update.later() } })) {
            UpdateSheet()
        }
        .sheet(isPresented: Binding(get: { diagnostics != nil }, set: { if !$0 { diagnostics = nil } })) {
            if let diagnostics {
                DiagnosticsSheet(model: diagnostics)
            }
        }
        // Help > Collect Diagnostics…, with the selected machine (ADR-0100 point 14).
        .onChange(of: requests.diagnostics, initial: true) { _, asked in
            if asked, requests.takeDiagnostics(), diagnostics == nil, let diagnosticsFactory {
                let selected = model.selectedItem.flatMap { $0.isCreation ? nil : $0.name }
                diagnostics = diagnosticsFactory.model(machine: selected)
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
                model: model, requests: requests, newMachine: { showsCreator = true }, find: { searchFocused = true })
        )
        .onOpenURL { open($0) }
        // A deleted machine's Settings window forgets its last pane (ADR-0079).
        .onChange(of: model.items.map(\.id)) { _, ids in
            if model.isLoaded {
                MachineSettingsMemory().forget(besides: Set(ids))
            }
        }
        .task {
            background.refresh()
            await update.check()
        }
        .task {
            await model.run()
        }
        .onAppear {
            model.selection = VirtualMachineID(storedSelection)
            model.isActive = scenePhase == .active
            model.isAppActive = NSApp.isActive
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.isAppActive = true
            license.reload()
            Task { await update.check() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            model.isAppActive = false
        }
        // The library met osmatesd of another build, which the update reads (ADR-0093 point 8).
        .onChange(of: model.otherBuild) { _, identity in
            if identity != nil {
                Task {
                    await update.check()
                    if update.situation.isFinished {
                        model.updateFinished()
                    }
                }
            }
        }
        .onChange(of: model.selection) { _, selection in
            storedSelection = selection?.description ?? ""
        }
        .onChange(of: scenePhase) { _, phase in
            model.isActive = phase == .active
            if phase == .active {
                background.refresh()
                Task {
                    await model.refreshThumbnails()
                    await model.refreshSSH()
                }
            }
        }
        .onChange(of: model.windowRequest) { _, request in
            guard let request else { return }
            // Only while OSMates is the app in use: a window never takes the focus from another app.
            if NSApp.isActive {
                WorkerActivation.show(worker: request.worker)
            }
            model.windowShown()
        }
    }

    @ViewBuilder private var detail: some View {
        if update.showsPending {
            UpdatePendingView()
        } else if !background.isEnabled || (model.connectionProblem != nil && !model.isLoaded) {
            ServiceUnavailableView()
        } else if let item = model.selectedItem {
            if item.isCreation {
                CreationDetailView(item: item)
            } else {
                MachineDetailView(item: item)
            }
        } else if model.isLoaded, model.items.isEmpty {
            ContentUnavailableView {
                Label("No Machines", systemImage: "macwindow.on.rectangle")
            } description: {
                Text("Create a machine with Linux, macOS or Windows.")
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

    // A question's link brings it forward (ADR-0077); a machine's link only opens its window (ADR-0079); a license file
    // is installed and Settings shows the result (ADR-0095). Anything else is dropped.
    private func open(_ url: URL) {
        if url.isFileURL, url.pathExtension.lowercased() == LicenseFile.pathExtension {
            Task {
                await license.install(fileAt: url)
                settingsPane = .license
                openSettings()
            }
            return
        }
        if ApprovalID(url: url) != nil {
            approvals.open(url)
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
        case .volumeFull, .volumeLow, .person, nil:
            Text(
                "Stop the machine: its guest waits for room on the Mac’s disk, so it is turned off at once unless Windows is installing updates"
            )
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
        case .forceStop: String(localized: "\(name) could not be forced to stop")
        case .delete: String(localized: "\(name) could not be deleted")
        case .cancel: String(localized: "The creation of \(name) could not stop")
        case .resume: String(localized: "The creation of \(name) could not resume")
        case .create: String(localized: "\(name) could not be created")
        case .compact: String(localized: "The disk of \(name) could not be compacted")
        case .ssh: String(localized: "\(name) could not be reached with ssh")
        case .sshSetup: String(localized: "The Include could not be added to ~/.ssh/config")
        case .renewHostKey: String(localized: "The host key of \(name) changed")
        case .controlAgent: String(localized: "The agent on \(name) could not be changed")
        case .undoAgentSession: String(localized: "The agent's session on \(name) could not be undone")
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
        if item.canDelete {
            Divider()
            Button("Delete…") { Task { await Confirmation.delete(item, in: model) } }
        }
    }
}

// osmatesd runs as a LaunchAgent the app registers, which macOS may want approved in Login Items.
struct ServiceUnavailableView: View {
    @Environment(BackgroundService.self) private var background
    @Environment(LibraryModel.self) private var model

    var body: some View {
        ContentUnavailableView {
            Label("OSMates Is Not Running", systemImage: "exclamationmark.triangle")
        } description: {
            switch background.registration {
            case .requiresApproval:
                Text("Allow OSMates in Login Items, so that it can run your machines in the background.")
            case .notRegistered, .notFound:
                if background.isOnReadOnlyVolume {
                    Text(BackgroundService.moveToApplications)
                } else {
                    Text("Register OSMates' background service, which runs your machines while this window is closed.")
                }
            case .enabled:
                Text(
                    model.connectionProblem.map { Explanation($0).description }
                        ?? String(localized: "The background service does not answer yet."))
            }
        } actions: {
            switch background.registration {
            case .requiresApproval:
                Button("Open Login Items Settings") { background.openLoginItemsSettings() }
            case .notRegistered, .notFound:
                Button("Register") {
                    background.register()
                    Task { await model.load() }
                }
                .disabled(background.isOnReadOnlyVolume)
                .accessibilityIdentifier("library.register")
            case .enabled:
                Button("Try Again") { Task { await model.load() } }
            }
            if let failure = background.failure {
                Text(failure)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
