import OSMatesPlatform
import OSMatesXPC
import SwiftUI

/// Composition root of the app: the LaunchAgent registration and the service, reached over XPC.
@main
struct OSMatesApp: App {
    static let launchAgent = LaunchAgentRegistration(plistName: "com.osmates.OSMates.Daemon.plist")

    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var model = ServiceModel(
        launchAgent: Self.launchAgent,
        connect: { XPCVirtualMachineService(connection: try DaemonConnection()) }
    )

    var body: some Scene {
        Window("OSMates", id: "main") {
            ContentView()
                .environment(model)
        }
        .defaultSize(width: 560, height: 420)
    }
}
