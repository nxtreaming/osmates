import AppKit
import OSMatesApplication
import OSMatesPlatform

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

    func applicationDidFinishLaunching(_ notification: Notification) {
        let commands = ["--register-daemon", "--unregister-daemon", FinishUpdateCommand.argument]
        if !commands.contains(where: arguments.contains) {
            OSMatesApp.updater.start()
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
        if let refusal = error as? LaunchAgentError {
            FileHandle.standardError.write(Data("osmatesd: \(refusal)\n".utf8))
        } else if let error {
            FileHandle.standardError.write(Data("osmatesd: \(error.localizedDescription)\n".utf8))
        }
        print("osmatesd: \(OSMatesApp.launchAgent.status)")
        Darwin.exit(error == nil ? EXIT_SUCCESS : EXIT_FAILURE)
    }
}
