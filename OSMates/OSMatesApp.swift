import Foundation
import OSMatesApplication
import OSMatesClients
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
    @State private var background = BackgroundService(launchAgent: Self.launchAgent)

    // One connection serves both ports; its interruptions tell the library to load again (ADR-0047).
    init() {
        let connection = DaemonConnection()
        let service = XPCVirtualMachineService(connection: connection)
        _library = State(
            initialValue: LibraryModel(
                service: service, jobs: service, reconnections: connection.interruptions, ssh: Self.ssh()))
    }

    // The include in ~/.ssh/config, Terminal and VS Code, with the CLI beside the app, for the library's SSH
    // (ADR-0056).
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
        }
        .defaultSize(width: 1040, height: 700)
        .commands {
            LibraryCommands()
        }

        Settings {
            SettingsView()
                .environment(library)
                .environment(background)
        }
    }
}
