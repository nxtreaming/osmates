import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation
import SwiftUI
import os

struct LibraryView: View {
    @Environment(LibraryModel.self) private var model
    @Environment(LibraryNavigation.self) private var navigation
    @Environment(ServiceRegistration.self) private var registration
    @Environment(WelcomeModel.self) private var welcome
    @Environment(WindowRequests.self) private var requests
    @Environment(ApprovalModel.self) private var approvals
    @Environment(AgentQuestions.self) private var questions
    @Environment(CloudConsentsModel.self) private var cloudConsents
    @Environment(RemoteMacsModel.self) private var remoteMacs
    @Environment(UpdateModel.self) private var update
    @Environment(ActivityModel.self) private var activity
    @Environment(RecordingsModel.self) private var recordings
    @Environment(CredentialsModel.self) private var credentials
    @Environment(AccountModel.self) private var account: AccountModel?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openURL
    @Environment(SettingsNavigation.self) private var settings
    @Environment(\.diagnostics) private var diagnosticsFactory
    @Environment(\.daemon) private var daemon
    @Environment(\.scenePhase) private var scenePhase
    // Written here, read once at launch by LibraryNavigation.restore(from:).
    @AppStorage(LibraryNavigation.selectionKey) private var storedSelection = ""
    @AppStorage(LibraryNavigation.machineViewKey) private var storedView = LibraryNavigation.MachineView.overview
    @AppStorage(LibraryNavigation.inspectorKey) private var storedInspector = true
    @State private var columns = NavigationSplitViewVisibility.automatic
    @State private var showsCreator = false
    @State private var diagnostics: DiagnosticsModel?
    // The sheet that takes the welcome's place once it has gone: one sheet at a time (ADR-0106).
    @State private var afterWelcome: AfterWelcome?
    // Only a welcome on screen calls welcomeDismissed; one about to show just yields.
    @State private var welcomeOnScreen = false
    // A question's link that came before the library met osmatesd, for the copy that runs it.
    @State private var unshownQuestion: URL?

    private enum AfterWelcome {
        case creator, diagnostics
    }

    var body: some View {
        LibraryShell(
            selection: Bindable(navigation).selection, machineView: Bindable(navigation).machineView,
            isInspectorShown: Bindable(navigation).isInspectorShown, columns: $columns,
            sections: LibrarySections(
                entries: model.visibleItems,
                waitingQuestions: MenuBarContent.questions(of: approvals, remoteMacs).count,
                remoteMacs: remoteMacs.macs),
            detail: navigation.detail(
                updatePending: update.showsPending, serviceRegistered: registration.isEnabled,
                remoteMacs: remoteMacs.macs),
            search: search, unavailable: unavailable,
            destination: { LibraryDestination(detail: $0) },
            updatePending: { UpdatePendingView() },
            serviceActions: {
                if registration.problem != nil || !registration.isEnabled {
                    ServiceRegistrationButtons()
                } else {
                    Button("Try Again") { Task { await model.load() } }
                }
            }
        )
        .environment(\.libraryHandlers, handlers)
        // Where an opened file goes (ADR-0122).
        .dropDestination(for: URL.self, isEnabled: model.status != nil) { urls, _ in
            #if DEBUG
                DropLog.took(urls, at: "library")
            #endif
            if let url = urls.first(where: \.isFileURL) {
                open(url)
            }
        }
        .dropConfiguration { _ in .oneFile }
        .accessibilityDropPoint(.center, description: Text("Create a machine from this file"))
        .sheet(isPresented: $showsCreator, onDismiss: creatorDismissed) {
            MachineCreatorSheet()
        }
        .sheet(isPresented: Binding(get: { update.isSheetShown }, set: { if !$0 { update.later() } })) {
            UpdateSheet()
        }
        .sheet(isPresented: Binding(get: { requests.moveSheet != nil }, set: { if !$0 { requests.endMoveSheet() } })) {
            if let id = requests.moveSheet, let entry = model.items.first(where: { $0.id == id }) {
                MoveMachineSheet(
                    entry: entry, volumes: model.volumes, size: { await model.moveSize(of: entry) },
                    move: { volume in Task { await model.move(entry, to: volume) } })
            }
        }
        .sheet(
            isPresented: Binding(
                get: { requests.updateMacOSSheet != nil }, set: { if !$0 { requests.endUpdateMacOSSheet() } })
        ) {
            if let id = requests.updateMacOSSheet, let entry = model.items.first(where: { $0.id == id }),
                let daemon
            {
                UpdateMacOSSheet(
                    model: UpdateMacOSModel(machine: entry.name, service: daemon.service, jobs: daemon.jobs),
                    account: entry.configuration?.account.user)
            }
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
        // New Machine from Template… opens the creator at the template's form (ADR-0161).
        .onChange(of: requests.creatorTemplate) { _, template in
            if template != nil, !showsCreator {
                newMachine()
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
                model: model, navigation: navigation, handlers: handlers, isSidebarShown: columns != .detailOnly,
                toggleSidebar: { columns = columns == .detailOnly ? .all : .detailOnly }, newMachine: newMachine,
                open: chooseFile)
        )
        .onOpenURL { open($0) }
        .onChange(of: model.otherBuild) { _, daemon in
            guard let link = unshownQuestion, let daemon else { return }
            unshownQuestion = nil
            handOn(link, to: daemon)
        }
        .onChange(of: model.isLoaded) { _, loaded in
            if loaded {
                unshownQuestion = nil
            }
        }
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
        // The model follows osmatesd for the app's life; the window asks for what it shows (ADR-0111).
        .onAppear {
            model.isActive = scenePhase == .active
            model.isShown = true
        }
        .onDisappear {
            model.isShown = false
            model.isActive = false
        }
        .onChange(of: navigation.selection) { _, selection in
            storedSelection = selection?.rawValue ?? ""
        }
        // Their models keep their own search, which goes with the destination as LibraryNavigation's do.
        .onChange(of: navigation.scope) { left, _ in
            switch left {
            case .activity: activity.filter.search = ""
            case .recordings: recordings.search = ""
            case .credentials: credentials.search = ""
            case .machines, .permissions: break
            }
        }
        .onChange(of: navigation.machineView) { _, view in
            storedView = view
        }
        .onChange(of: navigation.isInspectorShown) { _, shown in
            storedInspector = shown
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

    private var handlers: LibraryHandlers {
        let performer = LibraryPerformer(
            model: model, navigation: navigation, requests: requests, openWindow: openWindow)
        return LibraryHandlers(
            actions: { model.actions(of: $0, leaving: account?.leftOut ?? []) },
            offers: { LibraryPerformer.offers($0, $1, in: model) },
            perform: { performer.perform($0, on: $1) },
            primary: { entry in
                guard model.isAvailable else { return }
                Task { await model.performPrimaryAction(on: entry) }
            },
            newMachine: newMachine, open: chooseFile,
            openRemote: { mac, machine in
                openWindow(id: RemoteMachineWindow.id, value: RemoteMachineWindow.Key(mac: mac, machine: machine.id))
            },
            isAvailable: model.isAvailable)
    }

    private var search: Binding<String> {
        switch navigation.scope {
        case .machines: Bindable(model).searchText
        case .activity: Bindable(activity).filter.search
        case .recordings: Bindable(recordings).search
        case .credentials: Bindable(credentials).search
        case .permissions: Bindable(navigation).destinationSearch
        }
    }

    private var unavailable: LibraryUnavailable {
        let explanation =
            if let explanation = registration.problem?.explanation {
                explanation.description
            } else if !registration.isEnabled {
                String(
                    localized:
                        "Register OSMates’ background service, which runs your machines while this window is closed.")
            } else {
                model.connectionProblem.map { Explanation($0).description }
                    ?? String(localized: "The background service does not answer yet.")
            }
        return LibraryUnavailable(explanation: explanation, waitingFile: requests.creationFile?.name)
    }

    // Only the copy osmatesd runs from reads its questions (ADR-0093 point 3).
    private func handOn(_ link: URL, to daemon: ServiceIdentity) {
        guard !UpdateTransition.isSamePath(daemon.application, Bundle.main.bundleURL) else { return }
        AppLinkOpener.open(link, in: URL(filePath: daemon.application))
    }

    // Each osmates:// link, a question's https link or a dropped file opens its window or sheet; anything else is
    // dropped (ADR-0164, ADR-0077 point 8).
    private func open(_ url: URL) {
        if url.isFileURL, url.pathExtension == MachineBundle.pathExtension {
            openBundle(url)
            return
        }
        if url.isFileURL {
            requests.requestCreation(ChosenFiles.opened(url))
            return
        }
        if let link = ApprovalID(url: url)?.url ?? RemoteApprovalLink(url: url)?.url {
            if questions.open(link) {
                openWindow(id: AgentQuestionWindow.id)
            } else if let daemon = model.otherBuild {
                handOn(link, to: daemon)
            } else if !model.isLoaded {
                unshownQuestion = link
            }
            return
        }
        if CloudConsentID(url: url) != nil {
            if cloudConsents.open(url) {
                openWindow(id: CloudConsentWindow.id)
            }
            return
        }
        if UpdateModel.isLink(url) {
            update.change()
            return
        }
        if let link = AccountLink(url) {
            settings.showAccount(signingIn: link == .signIn, with: openWindow)
            if link == .signIn, let account {
                Task { await account.signIn() }
            }
            return
        }
        guard let link = AppLink(url) else {
            Logger(subsystem: "com.osmates.OSMates", category: "app").notice(
                "Dropped a link the app does not take: \(url.absoluteString, privacy: .public)")
            return
        }
        switch link.destination {
        case .library:
            navigation.show(machine: link.machine)
        case .snapshots:
            navigation.show(machine: link.machine, in: .snapshots)
        case .settings(let pane):
            if let pane {
                requests.requestPane(pane, of: link.machine)
            }
            openWindow(id: MachineSettingsWindow.id, value: link.machine)
        case .activity:
            navigation.show(.activity, machine: link.machine)
        case .recordings:
            navigation.show(.recordings, machine: link.machine)
        case .agent:
            openWindow(id: LocalAgentWindow.machineID, value: link.machine)
        }
    }

    // A bundle where the library keeps it selects its machine; a copy, as Finder's Duplicate makes, stays out of the
    // library (ADR-0159).
    private func openBundle(_ url: URL) {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        if let entry = model.items.first(where: {
            $0.bundle?.standardizedFileURL.resolvingSymlinksInPath().path == path
        }) {
            navigation.show(machine: entry.id)
            return
        }
        let copy = Explanation(
            problem: String(
                localized:
                    "“\(url.lastPathComponent)” is a copy of a machine, and OSMates keeps copies out of the library."
            ),
            suggestion: String(
                localized: "To run a copy of a machine, clone it in OSMates. You can delete this copy in Finder."),
            kind: .wrongInput)
        model.report(
            .open, machine: url.deletingPathExtension().lastPathComponent, error: ServiceFailure(explanation: copy))
    }

    private var blocksWelcome: Bool {
        showsCreator || afterWelcome != nil || othersBlockTheCreator
    }

    // A question waits in a window of its own, which blocks no sheet.
    private var othersBlockTheCreator: Bool {
        diagnostics != nil || update.isSheetShown || update.showsPending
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

    // File > Open…, which also takes another app's machine, as Import Machine… did (ADR-0117, ADR-0122).
    private func chooseFile() {
        LibraryPerformer.chooseFile { url in
            requests.requestCreation(ChosenFiles.opened(url))
        }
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
        LibraryActions.perform(
            action, for: failure, in: model, openURL: openURL, settings: settings, openWindow: openWindow)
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
        case .move: String(localized: "\(name) could not be moved")
        case .export: String(localized: "The disk of \(name) could not be exported")
        case .open: String(localized: "The machine could not be opened")
        case .ssh: String(localized: "\(name) could not be reached with ssh")
        case .renewHostKey: String(localized: "The host key of \(name) changed")
        case .controlAgent: String(localized: "The agent on \(name) could not be changed")
        case .undoAgentSession: String(localized: "The agent's session on \(name) could not be undone")
        case .pause: String(localized: "\(name) could not pause")
        case .resumeMachine: String(localized: "\(name) could not resume")
        case .suspend: String(localized: "\(name) could not be suspended")
        case .disc: String(localized: "The disc of \(name) could not change")
        case .showWindow: String(localized: "The window of \(name) could not be shown")
        case .makeTemplate: String(localized: "\(name) could not become a template")
        case .removeTemplate: String(localized: "\(name) could not become a machine again")
        }
    }
}
