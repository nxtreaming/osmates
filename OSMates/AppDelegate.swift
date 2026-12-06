import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPlatform
import OSMatesPresentation
import os

// `--register-daemon`, `--unregister-daemon` and `--finish-update` exit before any window opens, without the updater
// (ADR-0093 point 16). The first two take the login job and Remote's helper with osmatesd's LaunchAgent and exit with
// osmatesd's status (ADR-0123 point 7, ADR-0093 point 4).
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let arguments = ProcessInfo.processInfo.arguments

    func applicationWillFinishLaunching(_ notification: Notification) {
        #if DEBUG
            TestAppearance.apply()
        #endif
        let launchAgent = OSMatesApp.launchAgent
        let followers = [("login job", OSMatesApp.loginAgent), ("Remote's helper", OSMatesApp.remoteHelper)]
        if arguments.contains("--register-daemon") {
            finish {
                do {
                    try launchAgent.register(recording: OSMatesApp.installed.own.build?.signature)
                } catch let error as LaunchAgentError
                    where [.requiresApproval, .alreadyRegistered].contains(error)
                {
                    for (name, agent) in followers { Self.registerFollower(agent, name) }
                    throw error
                }
                for (name, agent) in followers { Self.registerFollower(agent, name) }
            }
        } else if arguments.contains(FinishUpdateCommand.argument) {
            NSApp.setActivationPolicy(.prohibited)
            let arguments = arguments
            Task { await FinishUpdateCommand.run(arguments) }
        } else if arguments.contains("--unregister-daemon") {
            Task {
                var failure: (any Error)?
                do {
                    try await launchAgent.unregister()
                } catch {
                    failure = error
                }
                for (_, agent) in followers { try? await agent.unregister() }
                exit(reporting: failure)
            }
        } else if OSMatesApp.mustMove {
            askToMove()
        }
    }

    // Before AppKit restores any window. The alert's modal loop would deliver the launch's open-application event, or a
    // reopen, on which the library window opens, so this launch takes both itself (ADR-0213).
    private func askToMove() -> Never {
        for event in [kAEOpenApplication, kAEReopenApplication] {
            NSAppleEventManager.shared().setEventHandler(
                self, andSelector: #selector(ignoreLaunchEvent(_:withReply:)),
                forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(event))
        }
        NSApp.activate()
        if MoveToApplicationsAlert.ask() == .showInFinder {
            NSWorkspace.shared.activateFileViewerSelecting([Self.original()])
        }
        Darwin.exit(EXIT_SUCCESS)
    }

    // The copy on the mounted disk image Gatekeeper translocated this one from, or this one (ADR-0236 point 15).
    private static func original() -> URL {
        let files = FileManager.default
        let volumes = files.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        let copies = volumes.flatMap { volume in
            ((try? files.contentsOfDirectory(at: volume, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "app" }
                .map { app in
                    let bundle = Bundle(url: app)
                    return AppLocation.Copy(
                        path: app.path(percentEncoded: false), identifier: bundle?.bundleIdentifier,
                        build: bundle?.infoDictionary?["CFBundleVersion"] as? String)
                }
        }
        let path = OSMatesApp.installed.location.original(
            among: copies, identifier: Bundle.main.bundleIdentifier,
            build: Bundle.main.infoDictionary?["CFBundleVersion"] as? String)
        return URL(filePath: path)
    }

    @objc private func ignoreLaunchEvent(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {}

    // Its failure is said and fails nothing. Already registered while launchd has no job is launchd still removing the
    // one an unregister ended, so it is tried again, before any window opens (ADR-0093 point 9).
    private static func registerFollower(_ agent: LaunchAgentRegistration, _ name: String) {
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
                FileHandle.standardError.write(Data("\(name): macOS still had its earlier registration.\n".utf8))
                return
            } catch {
                FileHandle.standardError.write(Data("\(name): \(error.localizedDescription)\n".utf8))
                return
            }
        }
    }

    // Here and not in the library window, so that OSMates follows osmatesd while no window shows (ADR-0111).
    func applicationDidFinishLaunching(_ notification: Notification) {
        // What the check of a launch for an App Intent reads (ADR-0180).
        let isDefault = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool
        Logger(subsystem: "com.osmates.OSMates", category: "launch").debug(
            "launch: default \(String(describing: isDefault), privacy: .public) active \(NSApp.isActive, privacy: .public)"
        )
        if !OSMatesApp.endsBeforeWindows {
            OSMatesApp.updater.start()
            AppLifetime.current?.start()
        }
    }

    // A library window an earlier quit left to restore keeps SwiftUI from presenting the welcome (ADR-0236).
    func application(_ app: NSApplication, shouldRestoreApplicationState coder: NSCoder) -> Bool {
        !OSMatesApp.opensWelcome
    }

    // While the menu bar extra shows, closing the library keeps OSMates open with its Dock icon (ADR-0111). Closing the
    // welcome opens the library, so the app stays (ADR-0236).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        if WelcomeWindowModel.handsOver {
            return false
        }
        return !(MenuBarPreference().isShown && !OSMatesApp.endsBeforeWindows)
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
