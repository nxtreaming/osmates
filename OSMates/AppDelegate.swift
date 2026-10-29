import AppKit
import OSMatesApplication
import OSMatesPlatform
import OSMatesPresentation

// `--register-daemon`, `--unregister-daemon` and `--finish-update` exit before any window opens, without the updater
// (ADR-0093 point 16).
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let arguments = ProcessInfo.processInfo.arguments

    func applicationWillFinishLaunching(_ notification: Notification) {
        let launchAgent = OSMatesApp.launchAgent
        if arguments.contains("--register-daemon") {
            finish {
                try launchAgent.register(recording: OSMatesApp.installed.own.build?.signature)
            }
        } else if arguments.contains(FinishUpdateCommand.argument) {
            NSApp.setActivationPolicy(.prohibited)
            let arguments = arguments
            Task { await FinishUpdateCommand.run(arguments) }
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

    // Here and not in the library window, so that OSMates follows osmatesd while no window shows (ADR-0111).
    func applicationDidFinishLaunching(_ notification: Notification) {
        if !OSMatesApp.runsCommand {
            OSMatesApp.updater.start()
            AppLifetime.current?.start()
        }
    }

    // While the menu bar extra shows, closing the library keeps OSMates open with its Dock icon (ADR-0111).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !(MenuBarPreference().isShown && !OSMatesApp.runsCommand)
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
        if let refusal = error as? LaunchAgentError {
            FileHandle.standardError.write(Data("osmatesd: \(refusal)\n".utf8))
        } else if let error {
            FileHandle.standardError.write(Data("osmatesd: \(error.localizedDescription)\n".utf8))
        }
        print("osmatesd: \(OSMatesApp.launchAgent.status)")
        Darwin.exit(error == nil ? EXIT_SUCCESS : EXIT_FAILURE)
    }
}
