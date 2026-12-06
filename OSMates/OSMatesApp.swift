import AppIntents
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesContracts
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation
import OSMatesReports
import OSMatesSSH
import OSMatesStorage
import OSMatesXPC
import SwiftUI
import os

@main
struct OSMatesApp: App {
    static let launchAgent = LaunchAgentRegistration(
        plistName: UpdateBootstrap.launchAgentPlist, buildKey: LaunchAgentRegistration.daemonBuildKey)
    // Registered after osmatesd's each time; they record no build (ADR-0123 point 7, ADR-0093 point 4).
    static let loginAgent = LaunchAgentRegistration(plistName: UpdateBootstrap.loginAgentPlist, buildKey: nil)
    static let remoteHelper = LaunchAgentRegistration(plistName: UpdateBootstrap.remoteAgentPlist, buildKey: nil)
    static let libraryWindow = "library"
    // SwiftUI matches an external event when its URL contains the string, so this takes every file (ADR-0122).
    static let openedFiles = "file:"
    // This app's build, which every message to osmatesd carries (ADR-0093).
    static let installed = AppSignature(launchPath: Bundle.main.bundleURL)
    // `--finish-update` opens no window (ADR-0093 point 16), nor a copy that has to move (ADR-0213).
    static let isHeadless = ProcessInfo.processInfo.arguments.contains(FinishUpdateCommand.argument) || mustMove
    static let runsCommand = ["--register-daemon", "--unregister-daemon", FinishUpdateCommand.argument].contains(
        where: ProcessInfo.processInfo.arguments.contains)
    // A copy on a disk image or translocated only asks to be moved to Applications, then quits (ADR-0213).
    static let mustMove = !runsCommand && installed.location.mustMove
    // The launches AppDelegate ends before any window, which follow neither notices nor questions and show neither the
    // updater nor the menu bar extra (ADR-0111).
    static let endsBeforeWindows = runsCommand || mustMove
    // Started once a launch with windows first reads the edition (ADR-0083, ADR-0164 point 19).
    static let updater = SoftwareUpdater.sparkle()
    // The welcome opens at launch, alone, until the person finishes it (ADR-0236).
    static let opensWelcome = !isHeadless && WelcomeWindowModel.opensAtLaunch

    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var library: LibraryModel
    @State private var navigation: LibraryNavigation
    @State private var settings = SettingsNavigation()
    @State private var approvals: ApprovalModel
    @State private var questions: AgentQuestions
    @State private var agentApps: AgentAppsModel
    @State private var permissions: PermissionsModel
    @State private var credentials: CredentialsModel
    @State private var activity: ActivityModel
    @State private var recordings: RecordingsModel
    @State private var registration: ServiceRegistration
    @State private var welcome: WelcomeWindowModel
    @State private var requests = WindowRequests()
    @State private var update: UpdateModel
    @AppStorage(MenuBarPreference.key) private var showsMenuBarExtra = false
    @State private var commandLine: CommandLineModel
    @State private var reports: ReportsModel
    @State private var remote: RemoteSettingsModel
    @State private var pairing: PairingModel
    @State private var nearbyMacs = NearbyMacsModel(nearby: BonjourNearbyMacs())
    @State private var remoteMacs: RemoteMacsModel
    @State private var viewers: RemoteViewersModel
    @State private var cloudConsents: CloudConsentsModel
    @State private var account: AccountModel
    @State private var managedPolicy: ManagedPolicyModel
    private let daemon: DaemonServices
    // A paired Mac's view comes through this Mac's osmates-remoted (ADR-0174).
    private let remoteConnector: any RemoteMacConnector
    private let diagnostics: DiagnosticsFactory
    private let notifications: AppNotifications

    // One connection serves every port; its interruptions reload the library (ADR-0047). An update finishes on a
    // connection of its own, which waits for a LaunchAgent registered again (ADR-0093 point 9).
    init() {
        let build = Self.installed.own.signature
        let connection = DaemonConnection.app(build: build)
        let service = XPCVirtualMachineService(connection: connection)
        daemon = DaemonServices(
            service: service, jobs: service, recordings: service, access: service, audit: service, credentials: service)
        remoteConnector = service
        // On every launch, a command's too: an intent whose dependency is missing fails at run time (ADR-0180).
        let shortcuts = MachineShortcuts(
            service: Self.libraryService(service), jobs: service, agent: Self.launchAgent,
            isOnReadOnlyVolume: Self.launchAgent.isOnReadOnlyVolume, isCommandLaunch: Self.runsCommand)
        AppDependencyManager.shared.add(dependency: shortcuts)
        diagnostics = Self.diagnostics(service: service)
        let notifications = AppNotifications()
        self.notifications = notifications
        let library = LibraryModel(
            service: Self.libraryService(service), jobs: service, reconnections: connection.interruptions,
            ssh: Self.ssh(),
            activation: LibraryModel.AppActivation(
                isActive: { NSApp.isActive }, bringForward: { WorkerActivation.show(worker: $0.worker) },
                askForAttention: { _ = NSApp.requestUserAttention(.informationalRequest) }),
            hostLocale: SystemHostLocale(),
            importSources: BookmarkedImportSources(), discChoice: HostDiscImages.chosen,
            organizationImages: service, registryLogins: Self.registryLogins)
        library.rowWords = LibraryWords.rowWords
        library.asksToNotify = { await notifications.authorization.ask() }
        _library = State(initialValue: library)
        let navigation = LibraryNavigation(library: library)
        navigation.restore(from: .standard)
        _navigation = State(initialValue: navigation)
        notifications.notices.navigation = navigation
        notifications.notices.library = library
        // Read at launch and again once osmatesd is registered, so Sparkle's own checks know the year of updates; a
        // check that finds none reads it again (ADR-0164 point 19).
        let account = AccountModel(
            source: Self.editionSource(service), account: service, teamReports: service,
            web: SystemWebAuthentication(), updater: Self.updater)
        _account = State(initialValue: account)
        // The organization's keys as osmatesd reads them, for the controls they manage (ADR-0195).
        _managedPolicy = State(initialValue: ManagedPolicyModel(source: service))
        // Sparkle starts once the first read ends, told or not, so that its launch check doesn't race it.
        if !Self.endsBeforeWindows {
            Task {
                await account.refresh()
                Self.updater.start()
            }
        }
        let registration = ServiceRegistration(
            control: Self.launchAgent, loginJob: Self.loginAgent, remoteHelper: Self.remoteHelper,
            isOnReadOnlyVolume: Self.launchAgent.isOnReadOnlyVolume,
            build: Self.installed.own.build?.signature, openLoginItems: { Self.launchAgent.openLoginItemsSettings() },
            whenRegistered: {
                await library.load()
                await account.refresh()
            })
        _registration = State(initialValue: registration)
        let approvals = ApprovalModel(
            access: service,
            alerts: ApprovalModel.Alerts(
                announce: notifications.approvals.announce, withdraw: notifications.approvals.withdraw))
        _approvals = State(initialValue: approvals)
        let notices = Self.notices(service: service, notifications: notifications)
        // From the start, not from a window, which a hidden launch may never show (ADR-0110 point 13).
        if !Self.endsBeforeWindows {
            Task { await notices.run() }
        }
        let agentApps = AgentAppsModel(
            setup: AgentAppsFactory.setup(
                osmates: Bundle.main.bundleURL.appending(path: "Contents/Helpers/osmates"),
                canRegister: !Self.launchAgent.isOnReadOnlyVolume))
        _agentApps = State(initialValue: agentApps)
        _permissions = State(initialValue: PermissionsModel(access: service))
        _credentials = State(initialValue: CredentialsModel(service: service))
        let activity = ActivityModel(
            audit: Self.activityTrail(service: service), machines: service, recordings: service,
            words: ActivityWords.rowWords)
        #if DEBUG
            TestActivityJournal.shared?.watchChanges(of: activity)
        #endif
        _activity = State(initialValue: activity)
        _recordings = State(
            initialValue: RecordingsModel(
                service: service, audit: service, edition: service,
                write: { export, folder in
                    try await RecordingExportWriter(files: HostFiles()).write(
                        export, to: folder.path(percentEncoded: false))
                }))
        // Quick Look copies a crash left (ADR-0107 point 13, ADR-0155 point 10).
        try? HostFiles().remove(RecordingView.quickLookFolder.path(percentEncoded: false))
        try? HostFiles().remove(MachineSnapshots.quickLookFolder.path(percentEncoded: false))
        let update = UpdateModel(
            transition: Self.transition(build: build, service: service),
            installedVersion: Self.installed.own.build?.version, relaunch: { Relaunch.now() },
            announce: { notifications.update.announce($0) })
        _update = State(initialValue: update)
        let commandLine = CommandLineModel(
            setup: CommandLineFactory.setup(app: Bundle.main.bundleURL, readOnly: Self.installed.isOnReadOnlyVolume),
            situation: { update.situation })
        _commandLine = State(initialValue: commandLine)
        let switches = Self.reportSwitches()
        let reporter = Self.reporter(switches: switches, service: service)
        let reports = ReportsModel(switches: switches, reporter: reporter)
        _reports = State(initialValue: reports)
        _remote = State(
            initialValue: RemoteSettingsModel(service: service, devices: service, passkeys: service, cloud: service))
        // A cloud client waits for the person's approval here, in a window of its own (ADR-0194).
        let cloudConsents = CloudConsentsModel(
            service: service,
            alerts: CloudConsentsModel.Alerts(
                announce: notifications.cloudClients.announce, withdraw: notifications.cloudClients.withdraw))
        _cloudConsents = State(initialValue: cloudConsents)
        // The app reads only its own helper's lines, parsed and written again there (ADR-0151 point 5).
        let lines: RemoteMacLines = { request in
            let (_, socket) = try await service.connectRemoteMac(request)
            return LineSocket(socket, limit: DeviceProtocol.maximumFrame)
        }
        _pairing = State(initialValue: PairingModel(service: service, connect: lines))
        let remoteMacs = RemoteMacsModel(
            devices: service, connect: lines,
            alerts: RemoteMacsModel.Alerts(
                announce: { notifications.approvals.announce($2, on: $0, named: $1) },
                withdraw: notifications.approvals.withdraw))
        _remoteMacs = State(initialValue: remoteMacs)
        let questions = AgentQuestions(approvals: approvals, remoteMacs: remoteMacs)
        _questions = State(initialValue: questions)
        notifications.approvals.questions = questions
        // With the window on screen the new question shows in its count; else its link opens or restores the window.
        notifications.approvals.isInFront = { NSApp.isActive && questions.isOnScreen }
        let viewers = RemoteViewersModel(service: service)
        _viewers = State(initialValue: viewers)
        if !Self.endsBeforeWindows {
            remoteMacs.follow()
            viewers.follow()
            cloudConsents.follow()
        }
        // Its first round a minute after a launch with windows, then a round a day (ADR-0126 point 10).
        if !Self.endsBeforeWindows, let reporter {
            Task { await reporter.run() }
        }
        _welcome = State(
            initialValue: WelcomeWindowModel { opening in
                WelcomeJourney(
                    opening: opening, record: WelcomeRecord(suite: nil), library: library, registration: registration,
                    account: account, reports: reports, agentApps: agentApps, questions: questions,
                    defaultUser: GuestUserName.suggested(from: NSUserName()),
                    availableKeys: { PublicKeys.available() },
                    open: { link in
                        NSWorkspace.shared.open(link == .downloadPage ? HelpLinks.download : HelpLinks.reportProblem)
                    })
            })
        AppLifetime.current = AppLifetime(
            library: library, approvals: approvals, update: update, registration: registration,
            commandLine: commandLine, askToFinishUpdate: { notifications.update.askToFinish() },
            showWaitingQuestion: { notifications.approvals.appBecameActive() })
    }

    private var menuBarExtraShown: Binding<Bool> {
        Binding(
            get: { showsMenuBarExtra && !Self.endsBeforeWindows },
            set: { shown in
                if !Self.endsBeforeWindows {
                    showsMenuBarExtra = shown
                }
            })
    }

    // The person's Docker logins for the creator's organization images. An app opened from the Finder has launchd's
    // PATH, so the folders Docker's credential helpers install in are added (ADR-0197).
    private static let registryLogins: MachineCreatorModel.Logins = { repositories in
        var environment = ProcessInfo.processInfo.environment
        let path = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PATH"] = [path, "/opt/homebrew/bin", "/usr/local/bin"].joined(separator: ":")
        return await DockerCredentials(environment: environment).credentials(forRepositories: repositories).credentials
    }

    private static func libraryService(_ service: XPCVirtualMachineService) -> any VirtualMachineService {
        #if DEBUG
            if UserDefaults.standard.bool(forKey: TestEmptyLibrary.key) {
                return TestEmptyLibrary(service: service)
            }
        #endif
        return service
    }

    // osmatesd decides; a Debug app may read TestAppEdition's file instead, for the UI tests of Settings > Account.
    private static func editionSource(_ service: XPCVirtualMachineService) -> any EditionSource {
        #if DEBUG
            if let test = TestAppEdition.named() {
                return test
            }
        #endif
        return service
    }

    private static func activityTrail(service: XPCVirtualMachineService) -> any AuditService {
        #if DEBUG
            if let fixture = TestActivityTrail.load() {
                return fixture
            }
        #endif
        return service
    }

    // A notice is not posted while the person looks at what it says: OSMates in front for a creation, a hung machine's
    // window in front (ADR-0110 point 9). A Debug app replays TestNoticeFixture in place of osmatesd.
    private static func notices(service: XPCVirtualMachineService, notifications: AppNotifications) -> NoticeModel {
        let posting = notifications.notices
        var source: any NoticeService = service
        #if DEBUG
            if let fixture = TestNoticeFixture.load(respond: { await posting.respond(to: $0, action: $1) }) {
                source = fixture
            }
        #endif
        return NoticeModel(
            service: source,
            alerts: NoticeModel.Alerts(
                post: { await posting.post($0) }, skip: { posting.skipped($0) }, withdraw: { posting.withdraw($0) },
                delivered: { await posting.delivered() },
                delivering: { await notifications.authorization.delivering() }, release: { Self.updater.told($0) }),
            context: NoticeModel.Context(
                appIsActive: { NSApp.isActive },
                frontmostProcess: { NSWorkspace.shared.frontmostApplication?.processIdentifier }))
    }

    static func transition(build: String, service: XPCVirtualMachineService) -> UpdateTransition {
        #if DEBUG
            if let fixture = TestUpdatePlan.transition(app: installed) {
                return fixture
            }
        #endif
        return UpdateTransition(
            service: XPCUpdateService(connection: .app(build: build, retryingLookup: true)), app: installed,
            agent: launchAgent, loginJob: loginAgent, remoteHelper: remoteHelper, lock: FileBundleLock(),
            lockFile: UpdateTransition.lockFile(in: .applicationSupportDirectory), processIdentifier: getpid(),
            isIdle: {
                // A failed listing is not idle: registering again ends osmatesd.
                guard let machines = try? await service.virtualMachines(), let jobs = try? await service.jobs() else {
                    return false
                }
                return machines.allSatisfy(\.state.isFinal) && jobs.allSatisfy(\.state.isFinal)
            })
    }

    // The same adapters as `osmates diagnostics` (DiagnosticsCommand.swift); the file the person chose is replaced only
    // once the archive is whole (ADR-0100).
    private static func diagnostics(service: XPCVirtualMachineService) -> DiagnosticsFactory {
        let app = AppFacts.installed(at: Bundle.main.bundleURL, build: installed.own.build)
        return DiagnosticsFactory(
            collector: DiagnosticsCollector(
                service: service, jobs: service, audit: service, daemonLog: service, log: SystemLog(app: app.path),
                reports: FileDiagnosticReports.forThisBuild, host: SystemHostFacts(), app: app),
            write: { try DiagnosticsFiles.replace(at: $0, contents: $1) })
    }

    private static func reportSwitches() -> DefaultsReportSwitches {
        #if DEBUG
            if let suite = TestReports.switchesSuite {
                return DefaultsReportSwitches(suite: suite)
            }
        #endif
        return DefaultsReportSwitches()
    }

    // Only a build whose Info.plist has OSMatesReportsURL sends, which only `make release` sets; a Debug build may send
    // into TestReports' folder instead (ADR-0126 point 2).
    private static func reporter(switches: DefaultsReportSwitches, service: XPCVirtualMachineService) -> Reporter? {
        let info = Bundle.main.infoDictionary ?? [:]
        var transport: (any ReportTransport)?
        var outbox = FileReportOutbox.standard
        var firstRound = ReportLimits.firstRound
        if let url = (info["OSMatesReportsURL"] as? String).flatMap(URL.init(string:)), url.scheme == "https" {
            transport = URLSessionReportTransport(url: url, version: Bundle.main.releaseVersion)
        }
        #if DEBUG
            if let test = TestReports.current {
                transport = test.transport
                outbox = test.outbox
                firstRound = .zero
            }
        #endif
        guard let transport else { return nil }
        let logger = Logger(subsystem: "com.osmates.OSMates", category: "reports")
        return Reporter(
            switches: switches, outbox: outbox, transport: transport, reports: FileDiagnosticReports.forThisBuild,
            host: SystemHostFacts(), library: { try await service.library() }, audit: service,
            hangs: MetricKitReports.hangs(on: SystemHostFacts.macOS),
            app: ReportApp(
                version: Bundle.main.releaseVersion,
                channel: ReportChannel(infoPlistValue: info["OSMatesReleaseChannel"] as? String)),
            firstRound: firstRound, log: { logger.notice("\($0, privacy: .public)") })
    }

    // The library's SSH: ~/.ssh/config's include and the CLI beside the app (ADR-0056).
    private static func ssh() -> SSHSetup {
        let editor = SSHConfigEditor(
            home: FileManager.default.homeDirectoryForCurrentUser, includedFile: SSHConfigEditor.defaultIncludedFile)
        let command = Bundle.main.bundleURL.appending(path: "Contents/Helpers/osmates")
        return SSHSetup(
            backup: (editor.backup.path as NSString).abbreviatingWithTildeInPath,
            command: ShellWords.quoted(command.path),
            includeStatus: {
                switch editor.status() {
                case .installed: .installed
                case .installedByHand: .installedByHand
                case .notInstalled: .notInstalled
                case .noFile: .noFile
                case .unreadable(let reason): .unreadable(reason)
                }
            },
            install: {
                if let change = try editor.planInstall() { try editor.apply(change) }
            },
            uninstall: {
                if let change = try editor.planUninstall() { try editor.apply(change) }
            },
            openTerminal: { try TerminalScript.open(command: command, machine: $0) },
            openVSCode: { try await VSCode.openRemote(host: $0, home: $1) },
            vsCodeAvailable: { VSCode.application() != nil },
            macNetworks: {
                let networks = SSHDialer.macNetworks()
                return SSHSetup.Networks(subnets: networks.subnets, addresses: networks.addresses)
            })
    }

    // Closing the library quits the app unless the menu bar extra is on (ADR-0111, ADR-0155). A machine's Settings
    // window matches no link and keeps no File > New Window, so none opens without a machine (ADR-0079, ADR-0122).
    var body: some Scene {
        Window("Library", id: Self.libraryWindow) {
            // A finish without a window asks osmatesd nothing beside its own (ADR-0093 point 16).
            if !Self.isHeadless {
                LibraryView()
                    .environment(library)
                    .environment(navigation)
                    .environment(settings)
                    .environment(registration)
                    .environment(welcome)
                    .environment(requests)
                    .environment(\.daemon, daemon)
                    .environment(\.diagnostics, diagnostics)
                    .environment(approvals)
                    .environment(questions)
                    .environment(cloudConsents)
                    .environment(update)
                    .environment(reports)
                    .environment(remoteMacs)
                    .environment(Self.updater)
                    .environment(permissions)
                    .environment(credentials)
                    .environment(activity)
                    .environment(recordings)
                    .environment(account)
                    // An open Machine Settings window prefers its own link (ADR-0079 point 5).
                    .handlesExternalEvents(
                        preferring: [Self.openedFiles], allowing: [AppLink.scheme, Self.openedFiles])
            }
        }
        .defaultSize(width: 1040, height: 700)
        .keyboardShortcut("0")
        // Hidden at launch while the welcome isn't finished, restored window included; Window > Library still opens it
        // (ADR-0236).
        .defaultLaunchBehavior(Self.isHeadless || Self.opensWelcome ? .suppressed : .automatic)
        .restorationBehavior(Self.opensWelcome ? .disabled : .automatic)
        .handlesExternalEvents(matching: [AppLink.scheme, Self.openedFiles])
        .commands {
            AboutCommands()
            UpdateCommands(updater: Self.updater)
            SettingsCommands()
            LibraryCommands()
            HelpCommands(welcome: welcome, requests: requests)
            InspectorCommands()
        }

        // The first run, one decision a page, as tall as each page and never restored; Help > Welcome to OSMates and the
        // library's Get Started… open it again (ADR-0236).
        Window("Welcome to OSMates", id: WelcomeWindowModel.windowID) {
            if !Self.isHeadless {
                WelcomeWindow()
                    .environment(welcome)
                    .environment(library)
                    .environment(navigation)
                    .environment(settings)
                    .environment(questions)
                    .environment(update)
                    .environment(account)
                    .environment(requests)
                    .environment(Self.updater)
                    .environment(\.diagnostics, diagnostics)
            }
        }
        .windowResizability(.contentSize)
        .windowBackgroundDragBehavior(.enabled)
        .defaultPosition(.center)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(Self.opensWelcome ? .presented : .suppressed)
        .handlesExternalEvents(matching: [])
        .commandsRemoved()

        // A waiting question in a window of its own, so the library stays usable while it waits. Opened by the
        // question's link, the notification, the menu bar extra or Answer…, never at launch; sized for the nine scopes
        // and three folders, and it scrolls past them (ADR-0155 point 11).
        Window("Agent Question", id: AgentQuestionWindow.id) {
            AgentQuestionWindow()
                .environment(questions)
        }
        .defaultSize(width: AgentQuestionView.idealSize.width, height: AgentQuestionView.idealSize.height)
        .windowResizability(.contentMinSize)
        .defaultPosition(.center)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
        .handlesExternalEvents(matching: [])
        .commandsRemoved()

        // A cloud client waiting for the person's approval, opened by its link or its notification (ADR-0194).
        Window("Cloud Client", id: CloudConsentWindow.id) {
            CloudConsentWindow()
                .environment(cloudConsents)
        }
        .defaultSize(width: CloudConsentView.idealSize.width, height: CloudConsentView.idealSize.height)
        .windowResizability(.contentMinSize)
        .defaultPosition(.center)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
        .handlesExternalEvents(matching: [])
        .commandsRemoved()

        // Off until turned on (ADR-0111); macOS 27 names the status item by its image's label.
        MenuBarExtra(isInserted: menuBarExtraShown) {
            MenuBarHost()
                .environment(library)
                .environment(navigation)
                .environment(questions)
                .environment(update)
                .environment(viewers)
        } label: {
            Image("osmates.menubar", label: Text("OSMates"))
        }
        .menuBarExtraStyle(.menu)

        // As wide as Settings, with its sidebar, search and Back and Forward; the title names the machine (ADR-0219).
        WindowGroup("Machine Settings", id: MachineSettingsWindow.id, for: VirtualMachineID.self) { $machine in
            if let machine {
                MachineSettingsWindow(machine: machine)
                    .environment(navigation)
                    .environment(settings)
                    .environment(requests)
                    .environment(registration)
                    .environment(account)
                    .environment(managedPolicy)
                    .environment(\.daemon, daemon)
            }
        }
        .windowResizability(.contentSize)
        .defaultSize(SettingsWindowSize.ideal)
        .handlesExternalEvents(matching: [])
        .commandsRemoved()

        // The person's own agent: one window from the Window menu, and one a machine from Ask Your Agent; never at
        // launch, and a link opens it without starting anything (ADR-0200).
        Window("Agent", id: LocalAgentWindow.libraryID) {
            LocalAgentWindow(machine: nil)
                .environment(library)
        }
        .defaultSize(width: LocalAgentView.idealSize.width, height: LocalAgentView.idealSize.height)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
        .handlesExternalEvents(matching: [])

        WindowGroup("Agent", id: LocalAgentWindow.machineID, for: VirtualMachineID.self) { $machine in
            if let machine {
                LocalAgentWindow(machine: machine)
                    .environment(library)
            }
        }
        .defaultSize(width: LocalAgentView.idealSize.width, height: LocalAgentView.idealSize.height)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
        .handlesExternalEvents(matching: [])
        .commandsRemoved()

        // A paired Mac's machine, a window each, opened from Remote Macs and never at launch (ADR-0174).
        WindowGroup("Remote Machine", id: RemoteMachineWindow.id, for: RemoteMachineWindow.Key.self) { $key in
            if let key {
                RemoteMachineWindow(key: key, connector: remoteConnector)
                    .environment(remoteMacs)
            }
        }
        .defaultSize(width: 1280, height: 840)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
        .handlesExternalEvents(matching: [])
        .commandsRemoved()

        // The Window menu lists it, as it lists the library; Help opens it too (ADR-0087).
        Window("Acknowledgments", id: AcknowledgmentsWindow.id) {
            AcknowledgmentsWindow()
        }
        .defaultSize(width: 820, height: 560)
        .windowResizability(.contentMinSize)
        .handlesExternalEvents(matching: [])

        // Not a Settings scene, whose window keeps a row of its own under the title for the toolbar, with no room for
        // Back and Forward beside the title (ADR-0218). Settings… and SettingsNavigation open it.
        Window("Settings", id: SettingsNavigation.windowID) {
            SettingsView()
                .environment(library)
                .environment(navigation)
                .environment(settings)
                .environment(requests)
                .environment(registration)
                .environment(Self.updater)
                .environment(commandLine)
                .environment(reports)
                .environment(remote)
                .environment(pairing)
                .environment(nearbyMacs)
                .environment(agentApps)
                .environment(account)
                .environment(managedPolicy)
        }
        .windowResizability(.contentSize)
        .defaultSize(SettingsWindowSize.ideal)
        .defaultPosition(.center)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .handlesExternalEvents(matching: [])
        .commandsRemoved()
    }
}
