import Foundation
import OSMatesDomain

// The worker's apps-only view, which the runner's control reaches on the main actor as it reaches the window
// (ADR-0249 point 2): a refusal is the state with its reason.
public struct SeamlessWindows: Sendable {
    public var set: @Sendable (_ on: Bool, _ opening: String?) async -> SeamlessState
    public var state: @Sendable () async -> SeamlessState
    public var endpoint: @Sendable (_ app: String?, _ opened: Bool) async throws -> SeamlessEndpoint

    public init(
        set: @escaping @Sendable (_ on: Bool, _ opening: String?) async -> SeamlessState,
        state: @escaping @Sendable () async -> SeamlessState,
        endpoint: @escaping @Sendable (_ app: String?, _ opened: Bool) async throws -> SeamlessEndpoint
    ) {
        self.set = set
        self.state = state
        self.endpoint = endpoint
    }
}

extension VirtualMachineRunner {
    static let noSeamlessWindows = "This worker shows no app windows of its own."

    public func setSeamless(_ on: Bool, opening: String?) async throws -> SeamlessState {
        guard let seamless else { throw ServiceError.guestFeatureUnavailable(Self.noSeamlessWindows) }
        return await seamless.set(on, opening)
    }

    public func seamlessState() async throws -> SeamlessState {
        guard let seamless else { throw ServiceError.guestFeatureUnavailable(Self.noSeamlessWindows) }
        return await seamless.state()
    }

    public func seamlessEndpoint(app: String?, opened: Bool) async throws -> SeamlessEndpoint {
        guard let seamless else { throw ServiceError.guestFeatureUnavailable(Self.noSeamlessWindows) }
        return try await seamless.endpoint(app, opened)
    }

    // MARK: - The guest's desktop (ADR-0249 point 5)

    // Whether the agent answers now, without waiting for one.
    public var desktopAgentAnswers: Bool {
        readyAgent() != nil
    }

    public func watchDesktop(after generation: UInt64?, waiting wait: Duration) async throws -> GuestWindowList {
        try await desktopAgent().watchWindows(after: generation, waiting: wait)
    }

    public func arrangeDesktop(_ order: [UInt64]) async throws -> UInt64 {
        try await desktopAgent().arrangeWindows(order)
    }

    public func act(onGuestWindow window: UInt64, _ action: GuestWindowAction) async throws -> GuestWindowActResult {
        try await desktopAgent().act(on: window, action)
    }

    public func guestApps(after digest: String?, waiting wait: Duration) async throws -> GuestAppList {
        try await desktopAgent().listApps(after: digest, waiting: wait)
    }

    public func guestAppIcon(_ id: String) async throws -> GuestAppIcon {
        try await desktopAgent().icon(ofApp: id)
    }

    public func openGuestApp(_ id: String) async throws {
        try await desktopAgent().openApp(id)
    }

    // MARK: - Launchers (ADR-0249 point 12)

    // The setting, on unless set off, as the run has it now.
    public var launchersOn: Bool {
        assignment?.spec.appLaunchers != false
    }

    // The apps of the guest's list that have a launcher now, none while the setting is off. osmatesd writes them once
    // it has every icon it asked for, so it is asked again after the icons went.
    public func launchers(for list: GuestAppList, with catalog: any LauncherCatalog) async throws -> Set<String> {
        guard launchersOn else { return [] }
        let asked = try await catalog.launcherApps(list.apps, digest: list.digest, of: id)
        guard !asked.wanted.isEmpty else { return Set(asked.launchers) }
        for hash in asked.wanted {
            guard let app = list.apps.first(where: { $0.icon == hash }) else { continue }
            let icon: GuestAppIcon
            do {
                icon = try await desktopAgent().icon(ofApp: app.id)
            } catch let error as ServiceError {
                log("The guest gave no icon of one of its apps: \(error)")
                continue
            }
            // The app's icon changed since the list, which the next list says.
            guard icon.hash == hash else { continue }
            try await catalog.launcherIcon(hash, pixels: icon.pixels, of: id)
        }
        return Set(try await catalog.launcherApps(list.apps, digest: list.digest, of: id).launchers)
    }

    // The agent that answers now; the view waits for none, as its watch's failure ends it.
    private func desktopAgent() throws -> any GuestAgent {
        try refuseWithoutGuestAgent()
        guard let agent = readyAgent() else {
            throw ServiceError.guestAgentUnavailable(
                "\(assignment?.spec.name ?? id.description)'s agent does not answer now.")
        }
        return agent
    }
}
