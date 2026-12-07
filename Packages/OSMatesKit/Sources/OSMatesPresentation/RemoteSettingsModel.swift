import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// Settings > Remote (ADR-0150, ADR-0151, ADR-0174, ADR-0194).
@MainActor
@Observable
public final class RemoteSettingsModel {
    // A change that failed, which the pane's alert words as a RecoverableFailure (ADR-0104).
    public struct Failure: Identifiable, Sendable {
        public enum Action: Hashable, Sendable {
            case local, create, revoke, network, unpair, allowKey, newKey, tailnet, invite, cloudClients, revokeClient
        }

        public let id = UUID()
        public var action: Action
        public var error: any Error
    }

    public private(set) var status: RemoteStatus?
    public private(set) var tokens: [RemoteToken] = []
    public private(set) var connections: [RemoteConnection] = []
    public private(set) var devices = RemoteDevices(thisMac: nil, paired: [], reached: [])
    // The cloud clients the person allowed.
    public private(set) var grants: [CloudGrant] = []
    // Why the last load failed, which the pane shows with Try Again.
    public private(set) var problem: (any Error)?
    public var failure: Failure?
    // The token just made, its secret shown this once.
    public private(set) var created: RemoteTokenCreated?
    // The link that adds a passkey, while its sheet shows.
    public private(set) var invite: PasskeyInvite?
    @ObservationIgnored private let service: any RemoteService
    @ObservationIgnored private let deviceService: any RemoteDeviceService
    @ObservationIgnored private let passkeyService: (any RemotePasskeyService)?
    @ObservationIgnored private let cloudService: (any CloudClientService)?
    // The New Token sheet's, which its close ends: a token made after it is revoked, its secret never shown.
    @ObservationIgnored private var tokenSheet = 0

    public init(
        service: any RemoteService, devices: any RemoteDeviceService, passkeys: (any RemotePasskeyService)? = nil,
        cloud: (any CloudClientService)? = nil
    ) {
        self.service = service
        deviceService = devices
        passkeyService = passkeys
        cloudService = cloud
    }

    public var url: String { status?.url ?? LocalListener.url }
    public var isLocalOn: Bool { status?.settings.local ?? false }
    // Something is on and osmatesd has not heard from osmates-remoted yet.
    public var isHelperMissing: Bool {
        (isLocalOn || isNetworkOn || isTailnetOn || isCloudOn) && status?.helperRunning == false
    }
    public var isNetworkOn: Bool { status?.settings.network ?? false }
    public var isNetworkListening: Bool { status?.networkListening ?? false }
    public var networkProblem: String? { status?.networkProblem }
    // This Network listens, but Bonjour doesn't announce this Mac to the person's other Macs.
    public var isLocalNetworkDenied: Bool { status?.localNetworkDenied ?? false }
    public var fingerprint: DeviceFingerprint? { status?.fingerprint ?? devices.thisMac }
    // Why This Network doesn't listen when the device key needs the person.
    public var keyProblem: DeviceKeyProblem? { status?.deviceKey }
    public var offersAllow: Bool { keyProblem == .needsPermission || keyProblem == .denied }
    public var offersNewKey: Bool { keyProblem?.needsNewKey ?? false }
    // While the helper reads the key with the keychain's dialog, which the person answers there.
    public private(set) var isAskingForKey = false
    public var isTailnetOn: Bool { status?.settings.tailnet ?? false }
    public var tailnet: TailnetState { status?.tailnet ?? .off }
    // A passkey is added only while the listener serves at a name.
    public var canAddPasskey: Bool { passkeyService != nil && tailnet.name != nil }
    public var isCloudOn: Bool { status?.settings.cloudClients ?? false }
    public var cloud: CloudState { status?.cloud ?? .off }
    // Cloud clients sign in on the tailnet page, so they need it on.
    public var canTurnCloudOn: Bool { cloudService != nil && isTailnetOn }

    public func reload() async {
        do {
            status = try await service.remoteStatus()
            tokens = try await service.remoteTokens().sorted { $0.createdAt < $1.createdAt }
            connections = try await service.remoteConnections()
            devices = try await deviceService.remoteDevices()
            grants = try await cloudService?.cloudGrants().sorted { $0.createdAt < $1.createdAt } ?? []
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

    // Each switch sends only itself, so that what the pane showed of the other never turns back a change made
    // elsewhere meanwhile (ADR-0150 point 6).
    public func setLocal(_ on: Bool) async {
        do {
            status = try await service.changeRemoteSettings(RemoteSettingsChange(local: on))
            connections = try await service.remoteConnections()
        } catch {
            failure = Failure(action: .local, error: error)
        }
    }

    // Off ends the paired Macs' sessions here; on listens on port 7331 for them alone.
    public func setNetwork(_ on: Bool) async {
        do {
            status = try await service.changeRemoteSettings(RemoteSettingsChange(network: on))
            connections = try await service.remoteConnections()
        } catch {
            failure = Failure(action: .network, error: error)
        }
    }

    // On asks Tailscale for this Mac's name and certificate; off signs every browser out.
    public func setTailnet(_ on: Bool) async {
        do {
            status = try await service.changeRemoteSettings(RemoteSettingsChange(tailnet: on))
        } catch {
            failure = Failure(action: .tailnet, error: error)
        }
    }

    // On listens on this Mac's loopback and adds a funnel from the tailnet name to it; off removes that funnel and ends
    // the cloud clients' sessions (ADR-0194).
    public func setCloudClients(_ on: Bool) async {
        do {
            status = try await service.changeRemoteSettings(RemoteSettingsChange(cloudClients: on))
            connections = try await service.remoteConnections()
        } catch {
            failure = Failure(action: .cloudClients, error: error)
        }
    }

    // Its sessions end now and its tokens stop working.
    public func revoke(_ grant: CloudGrant) async {
        do {
            try await cloudService?.revokeCloudGrant(grant.id)
        } catch {
            failure = Failure(action: .revokeClient, error: error)
        }
        await reload()
    }

    // The sessions a cloud client has now.
    public func connections(of grant: CloudGrant) -> [RemoteConnection] {
        connections.filter { $0.grant == grant.id }
    }

    // True once the link is made; it works once, within 10 minutes.
    @discardableResult
    public func invitePasskey() async -> Bool {
        guard let passkeyService else { return false }
        do {
            invite = try await passkeyService.invitePasskey()
            return true
        } catch {
            failure = Failure(action: .invite, error: error)
            return false
        }
    }

    public func forgetInvite() {
        invite = nil
        Task { await reload() }
    }

    // A Mac that connects here loses its sessions and grants here; one this Mac reaches goes from Remote Macs.
    public func unpair(_ id: RemoteDeviceID) async {
        do {
            _ = try await deviceService.unpairDevice(id.rawValue)
        } catch {
            failure = Failure(action: .unpair, error: error)
        }
        await reload()
    }

    // The keychain's own dialog shows in this session; Always Allow there lets this build use the key from then on.
    public func allowKey() async {
        isAskingForKey = true
        defer { isAskingForKey = false }
        do {
            status = try await deviceService.allowDeviceKey()
        } catch {
            failure = Failure(action: .allowKey, error: error)
        }
        await reload()
    }

    // Every paired Mac pairs again: the pane says so before it asks this.
    public func newKey() async {
        isAskingForKey = true
        defer { isAskingForKey = false }
        do {
            status = try await deviceService.renewDeviceKey().status
        } catch {
            failure = Failure(action: .newKey, error: error)
        }
        await reload()
    }

    // True once made; its secret stays in `created` until the sheet lets it go.
    @discardableResult
    public func createToken(named name: String, profile: AgentProfile, days: Int?) async -> Bool {
        let current = tokenSheet
        do {
            let made = try await service.createRemoteToken(
                RemoteTokenRequest(name: name.trimmingCharacters(in: .whitespaces), profile: profile, days: days))
            guard current == tokenSheet else {
                // Its secret is never shown; a token the revoke left stays listed with Revoke….
                do {
                    try await service.revokeRemoteToken(made.token.id.rawValue)
                } catch {
                    failure = Failure(action: .revoke, error: error)
                }
                await reload()
                return false
            }
            created = made
            await reload()
            return true
        } catch {
            guard current == tokenSheet else { return false }
            failure = Failure(action: .create, error: error)
            return false
        }
    }

    // The sheet closed, by Done or Cancel.
    public func forgetCreated() {
        tokenSheet += 1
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
