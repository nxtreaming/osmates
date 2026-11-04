import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// Settings > Remote > On This Mac: Local's switch and URL, the tokens and the sessions of their clients (ADR-0150).
@MainActor
@Observable
public final class RemoteSettingsModel {
    // A change that failed, which the pane's alert words as a RecoverableFailure (ADR-0104).
    public struct Failure: Identifiable, Sendable {
        public enum Action: Hashable, Sendable {
            case local, create, revoke
        }

        public let id = UUID()
        public var action: Action
        public var error: any Error
    }

    public private(set) var status: RemoteStatus?
    public private(set) var tokens: [RemoteToken] = []
    public private(set) var connections: [RemoteConnection] = []
    // Why the last load failed, which the pane shows with Try Again.
    public private(set) var problem: (any Error)?
    public var failure: Failure?
    // The token just made, its secret shown this once.
    public private(set) var created: RemoteTokenCreated?
    @ObservationIgnored private let service: any RemoteService

    public init(service: any RemoteService) {
        self.service = service
    }

    public var url: String { status?.url ?? LocalListener.url }
    public var isLocalOn: Bool { status?.settings.local ?? false }
    // Local is on and osmatesd has not heard from osmates-remoted yet.
    public var isHelperMissing: Bool { isLocalOn && status?.helperRunning == false }

    public func reload() async {
        do {
            status = try await service.remoteStatus()
            tokens = try await service.remoteTokens().sorted { $0.createdAt < $1.createdAt }
            connections = try await service.remoteConnections()
            problem = nil
        } catch {
            problem = error
        }
    }

    // Shows the helper starting, clients connecting and `osmates remote` changes while the pane is open.
    public func follow(every interval: Duration = .seconds(2)) async {
        while !Task.isCancelled {
            await reload()
            try? await Task.sleep(for: interval)
        }
    }

    public func setLocal(_ on: Bool) async {
        var settings = status?.settings ?? RemoteSettings()
        settings.local = on
        do {
            status = try await service.setRemoteSettings(settings)
            connections = try await service.remoteConnections()
        } catch {
            failure = Failure(action: .local, error: error)
        }
    }

    // True once made; its secret stays in `created` until the sheet lets it go.
    @discardableResult
    public func createToken(named name: String, profile: AgentProfile, days: Int?) async -> Bool {
        do {
            let made = try await service.createRemoteToken(
                RemoteTokenRequest(name: name.trimmingCharacters(in: .whitespaces), profile: profile, days: days))
            created = made
            await reload()
            return true
        } catch {
            failure = Failure(action: .create, error: error)
            return false
        }
    }

    public func forgetCreated() {
        created = nil
    }

    public func revoke(_ token: RemoteToken) async {
        do {
            try await service.revokeRemoteToken(token.id.rawValue)
        } catch {
            failure = Failure(action: .revoke, error: error)
        }
        await reload()
    }

    // The sessions a token's clients have now.
    public func connections(of token: RemoteToken) -> [RemoteConnection] {
        connections.filter { $0.token == token.id }
    }

    // The header a client sends, for the pane's Copy and the guide's examples.
    public static func header(for secret: String) -> String {
        "Authorization: Bearer \(secret)"
    }
}
