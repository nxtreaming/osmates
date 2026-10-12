import OSMatesApplication
import OSMatesPlatform
import OSMatesPresentation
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
            initialValue: LibraryModel(service: service, jobs: service, reconnections: connection.interruptions))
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
