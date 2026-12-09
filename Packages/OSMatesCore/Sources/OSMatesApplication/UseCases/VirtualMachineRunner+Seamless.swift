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
