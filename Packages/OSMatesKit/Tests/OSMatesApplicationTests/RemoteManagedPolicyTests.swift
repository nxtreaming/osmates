import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0195: Remote serves the person's switches within the organization's keys, refuses turning on a part a key turned
// off, and stops a part at once when a key arrives; the person's switches stay stored.
@Suite(.timeLimit(.minutes(1))) struct RemoteManagedPolicyTests {
    let world = AgentWorld()
    let store = FakeRemoteStore(settings: RemoteSettings(local: true, network: false))
    let launcher = FakeRemoteHelperLauncher()
    let ended = Locked<[AgentSessionID]>([])

    func remote(managed: ManagedPolicy = .unmanaged) -> RemoteSessions {
        let ended = ended
        return RemoteSessions(
            store: store, access: world.access, launcher: launcher,
            timing: RemoteSessions.Timing(poll: .milliseconds(5), wakePause: .milliseconds(10)),
            now: { world.clock.now }, sessionEnded: { id in ended.withLock { $0.append(id) } }, managed: managed)
    }

    func hello(_ secret: String) -> RemoteAgentHello {
        RemoteAgentHello(
            credential: .token(RemoteTokenDigest(of: secret)), era: .modern, resuming: nil,
            address: "127.0.0.1:52144", reportedName: "Claude Code")
    }

    @Test func aKeyThatTurnsAPartOffServesNoneOfItAndRefusesTurningItOn() async throws {
        let policy = ManagedPolicy(remoteLocal: false, remoteNetwork: false)
        let remote = remote(managed: policy)
        let made = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci"))

        #expect(try await remote.remoteStatus().settings.local == false)
        #expect(try await remote.helperState(after: nil, waiting: .zero).settings.local == false)
        await #expect(throws: ServiceError.remoteUnavailable("Local is off on this Mac")) {
            try await remote.open(hello(made.secret))
        }
        await #expect(throws: ServiceError.managed(.allowRemoteLocal, policy)) {
            try await remote.changeRemoteSettings(RemoteSettingsChange(local: true))
        }
        await #expect(throws: ServiceError.managed(.allowRemoteNetwork, policy)) {
            try await remote.changeRemoteSettings(RemoteSettingsChange(network: true))
        }
        _ = try await remote.changeRemoteSettings(RemoteSettingsChange(local: false))
        #expect(store.settings == RemoteSettings(local: false, network: false))
    }

    @Test func absentKeysServeThePersonsSwitches() async throws {
        let remote = remote()

        #expect(try await remote.remoteStatus().settings == RemoteSettings(local: true))
        _ = try await remote.changeRemoteSettings(RemoteSettingsChange(network: true))
        #expect(try await remote.remoteStatus().settings == RemoteSettings(local: true, network: true))
    }

    @Test func aKeyThatArrivesEndsThePartsSessionsAndItsRemovalServesThePersonsSwitchAgain() async throws {
        let remote = remote()
        let made = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let (session, _, _) = try await remote.open(hello(made.secret))

        await remote.followManagedPolicy(ManagedPolicy(remoteLocal: false))

        #expect(ended.value == [session.id])
        #expect(try await remote.remoteConnections().isEmpty)
        #expect(try await remote.remoteStatus().settings.local == false)
        #expect(store.settings?.local == true, "the person's switch stays")

        await remote.followManagedPolicy(.unmanaged)

        #expect(try await remote.remoteStatus().settings.local == true)
        _ = try await remote.open(hello(made.secret))
    }
}
