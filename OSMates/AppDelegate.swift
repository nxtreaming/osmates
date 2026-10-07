import AppKit

/// Handles the options that scripts and integration tests use to manage the LaunchAgent without the UI:
///
///     OSMates.app/Contents/MacOS/OSMates --register-daemon
///     OSMates.app/Contents/MacOS/OSMates --unregister-daemon
///
/// The process exits once the operation completes, before any window opens.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        let arguments = ProcessInfo.processInfo.arguments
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

    private func finish(_ operation: () throws -> Void) {
        do {
            try operation()
            exit(reporting: nil)
        } catch {
            exit(reporting: error)
        }
    }

    private func exit(reporting error: (any Error)?) -> Never {
        if let error {
            FileHandle.standardError.write(Data("osmatesd: \(error.localizedDescription)\n".utf8))
        }
        print("osmatesd: \(OSMatesApp.launchAgent.status)")
        Darwin.exit(error == nil ? EXIT_SUCCESS : EXIT_FAILURE)
    }
}
