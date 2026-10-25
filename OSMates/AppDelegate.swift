import AppKit
import OSMatesPlatform

// `--register-daemon` and `--unregister-daemon` exit before any window opens.
final class AppDelegate: NSObject, NSApplicationDelegate {
    let updater = SoftwareUpdater()
    private let arguments = ProcessInfo.processInfo.arguments

    func applicationWillFinishLaunching(_ notification: Notification) {
        let launchAgent = OSMatesApp.launchAgent
        if arguments.contains("--register-daemon") {
            finish { try launchAgent.register() }
        } else if arguments.contains("--unregister-daemon") {
            Task {
                do {
                    try await launchAgent.unregister()
                    exit(reporting: nil)
                } catch {
                    exit(reporting: error)
                }
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !arguments.contains("--register-daemon"), !arguments.contains("--unregister-daemon") {
            updater.start()
        }
    }

    private func finish(_ operation: () throws -> Void) {
        do {
            try operation()
            exit(reporting: nil)
        } catch {
            exit(reporting: error)
        }
    }

    private func exit(reporting error: (any Error)?) -> Never {
        if let refusal = error as? LaunchAgentRegistration.RegistrationError {
            FileHandle.standardError.write(Data("osmatesd: \(refusal)\n".utf8))
        } else if let error {
            FileHandle.standardError.write(Data("osmatesd: \(error.localizedDescription)\n".utf8))
        }
        print("osmatesd: \(OSMatesApp.launchAgent.status)")
        Darwin.exit(error == nil ? EXIT_SUCCESS : EXIT_FAILURE)
    }
}
