import AppKit
import OSMatesApplication
import OSMatesPlatform
import OSMatesPresentation

// `--register-daemon`, `--unregister-daemon` and `--finish-update` exit before any window opens, without the updater
// (ADR-0093 point 16). The first two take the login job with osmatesd's LaunchAgent and exit with osmatesd's status
// (ADR-0123 point 7).
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let arguments = ProcessInfo.processInfo.arguments

    func applicationWillFinishLaunching(_ notification: Notification) {
        let (launchAgent, loginAgent) = (OSMatesApp.launchAgent, OSMatesApp.loginAgent)
        if arguments.contains("--register-daemon") {
            finish {
                do {
                    try launchAgent.register(recording: OSMatesApp.installed.own.build?.signature)
                } catch let error as LaunchAgentError
                    where [.requiresApproval, .alreadyRegistered].contains(error)
                {
                    Self.registerLoginJob(loginAgent)
                    throw error
                }
                Self.registerLoginJob(loginAgent)
            }
        } else if arguments.contains(FinishUpdateCommand.argument) {
            NSApp.setActivationPolicy(.prohibited)
            let arguments = arguments
            Task { await FinishUpdateCommand.run(arguments) }
        } else if arguments.contains("--unregister-daemon") {
            Task {
                do {
                    try await launchAgent.unregister()
                    try? await loginAgent.unregister()
                    exit(reporting: nil)
                } catch {
                    try? await loginAgent.unregister()
                    exit(reporting: error)
                }
            }
        }
    }

    // Its failure is said and fails nothing. Already registered while launchd has no job is launchd still removing the
    // one an unregister ended, so it is tried again, before any window opens (ADR-0093 point 9).
    private static func registerLoginJob(_ agent: LaunchAgentRegistration) {
        let deadline = ContinuousClock.now + .seconds(10)
        while true {
            do {
                return try agent.register(recording: nil)
            } catch LaunchAgentError.alreadyRegistered
                where agent.status == .notRegistered && ContinuousClock.now < deadline
            {
                Thread.sleep(forTimeInterval: 0.5)
            } catch LaunchAgentError.alreadyRegistered where agent.status != .notRegistered {
                return
            } catch LaunchAgentError.requiresApproval {
                return
            } catch LaunchAgentError.alreadyRegistered {
                FileHandle.standardError.write(Data("login job: macOS still had its earlier registration.\n".utf8))
                return
            } catch {
                FileHandle.standardError.write(Data("login job: \(error.localizedDescription)\n".utf8))
                return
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
