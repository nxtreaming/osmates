import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesContracts
import OSMatesDomain
import OSMatesPlatform
import OSMatesPresentation
import OSMatesSSH
import OSMatesXPC
import SwiftUI

@main
struct OSMatesApp: App {
    static let launchAgent = LaunchAgentRegistration(plistName: "com.osmates.OSMates.Daemon.plist")
    static let libraryWindow = "library"

    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var library: LibraryModel
    @State private var approvals: ApprovalModel
    @State private var agents: AgentsModel
    @State private var background = BackgroundService(launchAgent: Self.launchAgent)
    @State private var requests = WindowRequests()
    private let daemon: DaemonServices
    private let notifications: AppNotifications

    // One connection serves every port; its interruptions reload the library (ADR-0047).
    init() {
        let connection = DaemonConnection.app()
        let service = XPCVirtualMachineService(connection: connection)
        daemon = DaemonServices(service: service, jobs: service)
        let notifications = AppNotifications()
        self.notifications = notifications
        _library = State(
            initialValue: LibraryModel(
                service: service, jobs: service, reconnections: connection.interruptions, ssh: Self.ssh(),
                announceDiff: { notifications.diffs.post($0) }))
        let approvals = ApprovalModel(
            access: service,
            alerts: ApprovalModel.Alerts(
                announce: notifications.approvals.announce, withdraw: notifications.approvals.withdraw))
        notifications.approvals.approvals = approvals
        _approvals = State(initialValue: approvals)
        _agents = State(initialValue: AgentsModel(access: service))
    }

    // The library's SSH: ~/.ssh/config's include and the CLI beside the app (ADR-0056).
    private static func ssh() -> SSHSetup {
        let editor = SSHConfigEditor(
            home: FileManager.default.homeDirectoryForCurrentUser, includedFile: SSHConfigEditor.defaultIncludedFile)
        let command = Bundle.main.bundleURL.appending(path: "Contents/Helpers/osmates")
        return SSHSetup(
            includeLines: editor.addedLines,
            createdLines: editor.createdLines,
            backup: (editor.backup.path as NSString).abbreviatingWithTildeInPath,
            command: SSHConfiguration.shellQuoted(command.path),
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

    // The library is the primary scene: closing it quits the app, which stops no machine and no creation. It takes
    // every link of the app's scheme; the machines' windows match none and keep no File > New Window, so none opens
    // without a machine (ADR-0079).
    var body: some Scene {
        Window("OSMates", id: Self.libraryWindow) {
            LibraryView()
                .environment(library)
                .environment(background)
                .environment(requests)
                .environment(\.daemon, daemon)
                .environment(approvals)
                .sheet(item: Binding(get: { approvals.current }, set: { _ in })) { question in
                    ApprovalSheet(question: question)
                        .environment(approvals)
                        .id(question.id)
                }
                .task { await approvals.run() }
                // osmates://approval/<id> brings that question forward in this window, and osmates://machine/<id>/…
                // opens that machine's window; LibraryView takes both.
                .handlesExternalEvents(preferring: [AppLink.scheme], allowing: [AppLink.scheme])
        }
        .defaultSize(width: 1040, height: 700)
        .handlesExternalEvents(matching: [AppLink.scheme])
        .commands {
            AboutCommands()
            UpdateCommands(updater: appDelegate.updater)
            LibraryCommands()
            HelpCommands()
        }

        WindowGroup("Snapshots", id: SnapshotsWindow.id, for: VirtualMachineID.self) { $machine in
            if let machine {
                SnapshotsWindow(machine: machine)
                    .environment(requests)
                    .environment(\.daemon, daemon)
            }
        }
        .defaultSize(width: 640, height: 560)
        .handlesExternalEvents(matching: [])
        .commandsRemoved()

        WindowGroup("Machine Settings", id: MachineSettingsWindow.id, for: VirtualMachineID.self) { $machine in
            if let machine {
                MachineSettingsWindow(machine: machine)
                    .environment(requests)
                    .environment(\.daemon, daemon)
            }
        }
        .defaultSize(width: 760, height: 520)
        .handlesExternalEvents(matching: [])
        .commandsRemoved()

        // Opened from the Help menu only (ADR-0087).
        Window("Acknowledgments", id: AcknowledgmentsWindow.id) {
            AcknowledgmentsWindow()
        }
        .defaultSize(width: 820, height: 560)
        .windowResizability(.contentMinSize)
        .handlesExternalEvents(matching: [])
        .commandsRemoved()

        Settings {
            SettingsView()
                .environment(library)
                .environment(background)
                .environment(agents)
                .environment(appDelegate.updater)
        }
    }
}
