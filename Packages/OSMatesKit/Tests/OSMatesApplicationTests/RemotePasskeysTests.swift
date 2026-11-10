import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The browser at the tailnet name (ADR-0174): links that add passkeys, sign-ins and Web Push subscriptions.
@Suite(.timeLimit(.minutes(1))) struct RemotePasskeysTests {
    let world = AgentWorld()
    static let site = TailnetName("studio.tail1234.ts.net")!
    let store = FakeRemoteStore(settings: RemoteSettings(tailnet: true))
    let launcher = FakeRemoteHelperLauncher()

    func remote() -> RemoteSessions {
        let world = world
        return RemoteSessions(
            store: store, access: world.access, launcher: launcher,
            timing: RemoteSessions.Timing(poll: .milliseconds(5), wakePause: .milliseconds(10)),
            now: { world.clock.now })
    }

    static func registration(code: String, credential: Data = Data([1, 2, 3]), name: String = "iPhone")
        -> PasskeyRegistration
    {
        PasskeyRegistration(
            code: code, name: name, site: site, credential: credential,
            publicKey: P256.Signing.PrivateKey().publicKey.derRepresentation, signCount: 0)
    }

    static func code(of invite: PasskeyInvite) -> String {
        String(invite.link.split(separator: "#").last ?? "")
    }

    @Test func aLinkNeedsTheListenerServingAndWorksOnceWithin10Minutes() async throws {
        let remote = remote()
        await #expect(throws: ServiceError.self) { try await remote.invitePasskey() }
        try await remote.reportTailnet(.serving(Self.site))
        let invite = try await remote.invitePasskey()
        #expect(invite.link.hasPrefix("https://studio.tail1234.ts.net:7332/passkeys/new#"))
        #expect(invite.expiresAt == world.clock.now.addingTimeInterval(600))
        let code = Self.code(of: invite)
        #expect(PasskeyInvite.isCode(code))

        let added = try await remote.registerPasskey(Self.registration(code: code))
        #expect(added.id.isPasskey && added.name == "iPhone")
        await #expect(throws: ServiceError.self) {
            try await remote.registerPasskey(Self.registration(code: code, credential: Data([9])))
        }
        let devices = try await remote.remoteDevices()
        #expect(devices.passkeys.map(\.name) == ["iPhone"] && devices.passkeys.first?.site == Self.site)
        #expect(try store.loadDevices().passkeys.count == 1)

        let late = Self.code(of: try await remote.invitePasskey())
        world.clock.advance(minutes: 11)
        await #expect(throws: ServiceError.deviceNotAllowed("the link that adds a passkey has expired: make a new one"))
        {
            try await remote.registerPasskey(Self.registration(code: late, credential: Data([7])))
        }
        await #expect(throws: ServiceError.self) {
            try await remote.registerPasskey(Self.registration(code: PasskeyInvite.makeCode()))
        }
    }

    @Test func aNameOrKeyRefusedLeavesTheLinkForAnotherTry() async throws {
        let remote = remote()
        try await remote.reportTailnet(.serving(Self.site))
        let code = Self.code(of: try await remote.invitePasskey())
        await #expect(throws: ServiceError.self) {
            try await remote.registerPasskey(Self.registration(code: code, name: " "))
        }
        var odd = Self.registration(code: code)
        odd.publicKey = Data("not a key".utf8)
        await #expect(throws: ServiceError.self) { try await remote.registerPasskey(odd) }
        #expect(try await remote.registerPasskey(Self.registration(code: code)).name == "iPhone")
    }

    @Test func aPasskeyIsTheNameItWasMadeAtAndTheStateCarriesItWhileTheListenerIsOn() async throws {
        let remote = remote()
        try await remote.reportTailnet(.serving(Self.site))
        let code = Self.code(of: try await remote.invitePasskey())
        try await remote.reportTailnet(.serving(TailnetName("laptop.tail1234.ts.net")!))
        await #expect(throws: ServiceError.self) { try await remote.registerPasskey(Self.registration(code: code)) }

        try await remote.reportTailnet(.serving(Self.site))
        let added = try await remote.registerPasskey(
            Self.registration(code: Self.code(of: try await remote.invitePasskey())))
        let state = try await remote.helperHello(RemoteHelperHello(fingerprint: nil))
        #expect(state.passkeys.map(\.id) == [added.id])
        #expect(try await remote.pairedReference(added.id) == added)
        #expect(try await remote.remoteStatus().passkeys == 1)

        _ = try await remote.changeRemoteSettings(RemoteSettingsChange(tailnet: false))
        #expect(try await remote.helperHello(RemoteHelperHello(fingerprint: nil)).passkeys.isEmpty)
        await #expect(throws: ServiceError.self) { try await remote.pairedReference(added.id) }
        #expect(try await remote.remoteStatus().tailnet == .off)
    }

    @Test func aSignInsCounterMustRiseUnlessItKeepsNone() async throws {
        let remote = remote()
        try await remote.reportTailnet(.serving(Self.site))
        let added = try await remote.registerPasskey(
            Self.registration(code: Self.code(of: try await remote.invitePasskey())))
        #expect(try await remote.passkeySignedIn(added.id, signCount: 0) == added)
        _ = try await remote.passkeySignedIn(added.id, signCount: 4)
        await #expect(
            throws: ServiceError.deviceNotAllowed("its passkey's counter went back, as a copied passkey's does")
        ) {
            try await remote.passkeySignedIn(added.id, signCount: 4)
        }
        #expect(try store.loadDevices().passkeys.first?.signCount == 4)
        await #expect(throws: ServiceError.deviceNotAllowed("its passkey was removed from this Mac")) {
            try await remote.passkeySignedIn(.passkey(), signCount: 1)
        }
    }

    @Test func subscriptionsBelongToTheirPasskeyAndGoWithIt() async throws {
        let remote = remote()
        try await remote.reportTailnet(.serving(Self.site))
        let added = try await remote.registerPasskey(
            Self.registration(code: Self.code(of: try await remote.invitePasskey())))
        func subscription(_ path: String) -> PushSubscription {
            PushSubscription(
                endpoint: "https://web.push.apple.com/\(path)",
                p256dh: P256.KeyAgreement.PrivateKey().publicKey.x963Representation, auth: Data(count: 16),
                addedAt: .now)!
        }
        for path in (0..<10).map(String.init) {
            try await remote.addPushSubscription(subscription(path), for: added.id)
        }
        try await remote.addPushSubscription(subscription("9"), for: added.id)
        var kept = try store.loadDevices().passkeys.first?.subscriptions.map(\.endpoint) ?? []
        #expect(kept.count == Passkey.maximumSubscriptions && kept.last == "https://web.push.apple.com/9")
        try await remote.removePushSubscription("https://web.push.apple.com/9", for: added.id)
        kept = try store.loadDevices().passkeys.first?.subscriptions.map(\.endpoint) ?? []
        #expect(!kept.contains("https://web.push.apple.com/9"))
        #expect(try await remote.remoteDevices().passkeys.first?.notifications == 7)
        #expect(
            try await remote.helperHello(RemoteHelperHello(fingerprint: nil)).passkeys.first?.subscriptions.count == 7)

        let removed = try await remote.unpairDevice(added.id.rawValue)
        #expect(removed == added)
        #expect(try store.loadDevices().passkeys.isEmpty)
        #expect(try await remote.helperHello(RemoteHelperHello(fingerprint: nil)).passkeys.isEmpty)
    }
}
