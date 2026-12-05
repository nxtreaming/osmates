import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// osmatesd's LaunchAgent as the app registers it, which runs the machines also after the app quits (ADR-0005). The
// first run registers by itself; after it, Register is the person's choice (ADR-0106). The login job and Remote's
// helper follow it: each registration that succeeded or waits for approval registers them after it, and Unregister
// removes all three (ADR-0123 point 7, ADR-0093 point 4).
@MainActor
@Observable
public final class ServiceRegistration {
    public private(set) var status: LaunchAgentStatus
    public private(set) var loginStatus: LaunchAgentStatus
    public let isOnReadOnlyVolume: Bool
    // The last registration's failure, until the agent is enabled or registered again.
    public private(set) var failure: LaunchAgentError?
    // The login job's, kept apart so that osmatesd's status reads as before.
    public private(set) var loginFailure: LaunchAgentError?
    public private(set) var unregisterFailure: String?
    public private(set) var isRegistering = false

    private let control: any LaunchAgentControl
    private let loginJob: any LaunchAgentControl
    // Shows nothing: it exits as it starts until Remote serves something.
    private let remoteHelper: any LaunchAgentControl
    private let build: String?
    private let openLoginItems: @MainActor () -> Void
    private let whenRegistered: @MainActor () async -> Void
    private let registerRetry: (every: Duration, within: Duration)

    // `build` is this app's signature, which every registration records (ADR-0093 point 9); `whenRegistered` loads
    // the library from the osmatesd a registration started.
    public init(
        control: any LaunchAgentControl, loginJob: any LaunchAgentControl, remoteHelper: any LaunchAgentControl,
        isOnReadOnlyVolume: Bool, build: String?, openLoginItems: @escaping @MainActor () -> Void,
        whenRegistered: @escaping @MainActor () async -> Void,
        registerRetry: (every: Duration, within: Duration) = (.milliseconds(500), .seconds(10))
    ) {
        self.control = control
        self.loginJob = loginJob
        self.remoteHelper = remoteHelper
        self.isOnReadOnlyVolume = isOnReadOnlyVolume
        self.build = build
        self.openLoginItems = openLoginItems
        self.whenRegistered = whenRegistered
        self.registerRetry = registerRetry
        status = control.status
        loginStatus = loginJob.status
    }

    public var isEnabled: Bool { status == .enabled }

    // osmatesd runs for the person but no login starts a machine, as after the login job alone was removed.
    public var loginItemMissing: Bool {
        status == .enabled && loginStatus == .notRegistered
    }

    public var problem: BackgroundServiceProblem? {
        BackgroundServiceProblem(status: status, isOnReadOnlyVolume: isOnReadOnlyVolume, failure: failure)
    }

    // Why a Register left the login job unregistered, worded as `problem` words osmatesd's (ADR-0104).
    public var loginProblem: Explanation? {
        guard loginStatus == .notRegistered, let loginFailure else { return nil }
        switch loginFailure {
        case .readOnlyVolume:
            return BackgroundServiceProblem.readOnlyVolume.explanation
        case .missingFromApp:
            return Explanation(
                problem: "This copy of OSMates lacks its login item.", suggestion: "Download OSMates again.")
        case .alreadyRegistered:
            return Explanation(
                problem: "macOS still had OSMates' earlier login item.", suggestion: "Register it again in a moment.")
        case .failed(let reason):
            return Explanation(problem: "macOS didn't register OSMates' login item: \(reason)")
        case .requiresApproval:
            return nil
        }
    }

    // Only macOS's own failure: the other problems say what to do instead.
    public var offersTryAgain: Bool {
        if case .failed? = problem { true } else { false }
    }

    // Only for an account that never recorded a registering build: an Unregister keeps the record, so it stays.
    @discardableResult
    public func registerOnFirstRun() async -> Bool {
        refresh()
        guard control.registeredBuild == nil, status == .notRegistered, !isOnReadOnlyVolume, build != nil else {
            return false
        }
        await register()
        return true
    }

    // Register and Try Again, which may come right after an Unregister.
    public func register() async {
        guard !isRegistering else { return }
        isRegistering = true
        defer { isRegistering = false }
        do {
            try await control.register(recording: build, retrying: registerRetry)
            failure = nil
            unregisterFailure = nil
        } catch let error as LaunchAgentError {
            failure = error
        } catch {
            failure = .failed(error.localizedDescription)
        }
        if failure == nil || failure == .requiresApproval {
            await registerLoginJob()
            try? await remoteHelper.register(recording: nil, retrying: registerRetry)
        }
        refresh()
        if isEnabled {
            await whenRegistered()
        }
    }

    // After osmatesd's, and from the Power pane's Register. Its run at the registration acts only in a session that had
    // no login run yet (ADR-0123 point 4).
    public func registerLoginJob() async {
        do {
            try await loginJob.register(recording: nil, retrying: registerRetry)
            loginFailure = nil
        } catch LaunchAgentError.requiresApproval {
            loginFailure = nil
        } catch let error as LaunchAgentError {
            loginFailure = error
        } catch {
            loginFailure = .failed(error.localizedDescription)
        }
        loginStatus = loginJob.status
    }

    public func unregister() async {
        do {
            try await control.unregister()
            unregisterFailure = nil
        } catch {
            unregisterFailure = error.localizedDescription
        }
        try? await loginJob.unregister()
        try? await remoteHelper.unregister()
        refresh()
    }

    // No API says when the person turns the agent on in Login Items, so the app reads it again as it comes back.
    public func refresh() {
        status = control.status
        loginStatus = loginJob.status
        if status == .enabled {
            failure = nil
        }
        if loginStatus == .enabled {
            loginFailure = nil
        }
    }

    // The person's approval in Login Items, which no API announces: a read that finds osmatesd enabled loads the
    // library as a registration does.
    public func checkApproval() async {
        let wasEnabled = isEnabled
        refresh()
        if !wasEnabled, isEnabled {
            await whenRegistered()
        }
    }

    public func perform(_ action: RecoveryAction) {
        if action == .openLoginItems {
            openLoginItems()
        }
    }
}
