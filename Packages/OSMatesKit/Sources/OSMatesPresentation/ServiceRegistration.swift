import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// osmatesd's LaunchAgent as the app registers it, which runs the machines also after the app quits (ADR-0005). The
// first run registers by itself; after it, Register is the person's choice (ADR-0106).
@MainActor
@Observable
public final class ServiceRegistration {
    public private(set) var status: LaunchAgentStatus
    public let isOnReadOnlyVolume: Bool
    // The last registration's failure, until the agent is enabled or registered again.
    public private(set) var failure: LaunchAgentError?
    public private(set) var unregisterFailure: String?
    public private(set) var isRegistering = false

    private let control: any LaunchAgentControl
    private let build: String?
    private let openLoginItems: @MainActor () -> Void
    private let whenRegistered: @MainActor () async -> Void
    private let registerRetry: (every: Duration, within: Duration)

    // `build` is this app's signature, which every registration records (ADR-0093 point 9); `whenRegistered` loads
    // the library from the osmatesd a registration started.
    public init(
        control: any LaunchAgentControl, isOnReadOnlyVolume: Bool, build: String?,
        openLoginItems: @escaping @MainActor () -> Void, whenRegistered: @escaping @MainActor () async -> Void,
        registerRetry: (every: Duration, within: Duration) = (.milliseconds(500), .seconds(10))
    ) {
        self.control = control
        self.isOnReadOnlyVolume = isOnReadOnlyVolume
        self.build = build
        self.openLoginItems = openLoginItems
        self.whenRegistered = whenRegistered
        self.registerRetry = registerRetry
        status = control.status
    }

    public var isEnabled: Bool { status == .enabled }

    public var problem: BackgroundServiceProblem? {
        BackgroundServiceProblem(status: status, isOnReadOnlyVolume: isOnReadOnlyVolume, failure: failure)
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
        refresh()
        if isEnabled {
            await whenRegistered()
        }
    }

    public func unregister() async {
        do {
            try await control.unregister()
            unregisterFailure = nil
        } catch {
            unregisterFailure = error.localizedDescription
        }
        refresh()
    }

    // No API says when the person turns the agent on in Login Items, so the app reads it again as it comes back.
    public func refresh() {
        status = control.status
        if status == .enabled {
            failure = nil
        }
    }

    public func perform(_ action: RecoveryAction) {
        if action == .openLoginItems {
            openLoginItems()
        }
    }
}
