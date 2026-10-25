import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesPlatform
import OSMatesPresentation
import OSMatesSSH
import OSMatesXPC
import SwiftUI
import UserNotifications

@main
struct OSMatesApp: App {
    static let launchAgent = LaunchAgentRegistration(plistName: "com.osmates.OSMates.Daemon.plist")
    static let libraryWindow = "library"

    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var library: LibraryModel
    @State private var approvals: ApprovalModel
    @State private var agents: AgentsModel
    @State private var background = BackgroundService(launchAgent: Self.launchAgent)
    private let notifier: ApprovalNotifier

    // One connection serves every port; its interruptions reload the library (ADR-0047).
    init() {
        let connection = DaemonConnection.app()
        let service = XPCVirtualMachineService(connection: connection)
        _library = State(
            initialValue: LibraryModel(
                service: service, jobs: service, reconnections: connection.interruptions, ssh: Self.ssh()))
        let notifier = ApprovalNotifier()
        let approvals = ApprovalModel(
            access: service,
            alerts: ApprovalModel.Alerts(announce: notifier.announce, withdraw: notifier.withdraw))
        notifier.approvals = approvals
        UNUserNotificationCenter.current().delegate = notifier
        self.notifier = notifier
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

    // The library is the primary scene: closing it quits the app, which stops no machine and no creation.
    var body: some Scene {
        Window("OSMates", id: Self.libraryWindow) {
            LibraryView()
                .environment(library)
                .environment(background)
                .environment(approvals)
                .sheet(item: Binding(get: { approvals.current }, set: { _ in })) { question in
                    ApprovalSheet(question: question)
                        .environment(approvals)
                        .id(question.id)
                }
                .task { await approvals.run() }
                // osmates://approval/<id> brings that question forward in this window and does nothing else.
                .handlesExternalEvents(preferring: [ApprovalID.scheme], allowing: [ApprovalID.scheme])
                .onOpenURL { url in approvals.open(url) }
        }
        .defaultSize(width: 1040, height: 700)
        .commands {
            UpdateCommands(updater: appDelegate.updater)
            LibraryCommands()
        }

        Settings {
            SettingsView()
                .environment(library)
                .environment(background)
                .environment(agents)
                .environment(appDelegate.updater)
        }
    }
}
