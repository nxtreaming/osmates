import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// Settings > Remote > On This Mac: Local's switch, its URL, and tokens made, shown once and revoked (ADR-0150 point 6).
@MainActor @Suite(.timeLimit(.minutes(1))) struct RemoteSettingsModelTests {
    let service = FakeRemoteService()

    @Test func localIsOffUntilThePersonTurnsItOn() async {
        let model = RemoteSettingsModel(service: service)
        await model.reload()
        #expect(!model.isLocalOn && model.url == "http://127.0.0.1:7330/mcp" && model.tokens.isEmpty)

        await model.setLocal(true)
        #expect(model.isLocalOn && model.isHelperMissing, "osmates-remoted connects later")
        await service.helperStarted()
        await model.reload()
        #expect(!model.isHelperMissing)
        await model.setLocal(false)
        #expect(!model.isLocalOn && !model.isHelperMissing)
    }

    @Test func theOpenPaneFollowsOsmatesd() async throws {
        let model = RemoteSettingsModel(service: service)
        let following = Task { await model.follow(every: .milliseconds(20)) }
        defer { following.cancel() }
        await model.setLocal(true)
        #expect(model.isHelperMissing)

        await service.helperStarted()
        try await eventually { !model.isHelperMissing }
        let made = try await service.createRemoteToken(RemoteTokenRequest(name: "cli"))
        await service.connect(
            RemoteConnection(
                session: "remote:" + RemoteSessionID().rawValue, token: made.token.id, tokenName: "cli", era: .modern,
                address: "127.0.0.1:52144", reportedName: nil, startedAt: .now, attached: true))
        try await eventually { model.tokens.map(\.name) == ["cli"] && model.connections(of: made.token).count == 1 }
        _ = try await service.setRemoteSettings(RemoteSettings(local: false))
        try await eventually { !model.isLocalOn && model.connections.isEmpty }
    }

    func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(condition())
    }

    @Test func aTokensSecretIsShownOnceThenForgotten() async throws {
        let model = RemoteSettingsModel(service: service)
        #expect(await model.createToken(named: " ci ", profile: .readOnly, days: nil))
        let created = try #require(model.created)
        #expect(created.token.name == "ci" && created.token.profile == .readOnly)
        #expect(RemoteTokenSecret(created.secret) != nil)
        #expect(model.tokens == [created.token])
        #expect(RemoteSettingsModel.header(for: created.secret) == "Authorization: Bearer \(created.secret)")
        model.forgetCreated()
        #expect(model.created == nil && model.tokens.count == 1)

        #expect(await model.createToken(named: "ci", profile: .operator, days: nil) == false)
        #expect(model.failure?.action == .create)
    }

    @Test func revokingATokenEndsItsSessions() async throws {
        let model = RemoteSettingsModel(service: service)
        await model.createToken(named: "ci", profile: .operator, days: 7)
        let token = try #require(model.tokens.first)
        await service.connect(
            RemoteConnection(
                session: "remote:" + RemoteSessionID().rawValue, token: token.id, tokenName: "ci", era: .modern,
                address: "127.0.0.1:52144", reportedName: "Claude Code", startedAt: .now, attached: true))
        await model.reload()
        #expect(model.connections(of: token).count == 1)

        await model.revoke(token)
        #expect(model.tokens.isEmpty && model.connections.isEmpty && model.failure == nil)
    }

    @Test func aFailedLoadSaysWhyAndAFailedChangeAlerts() async {
        await service.failing(.remoteUnavailable("this osmatesd serves no Remote"))
        let model = RemoteSettingsModel(service: service)
        await model.reload()
        #expect(model.problem != nil)
        await model.setLocal(true)
        #expect(model.failure?.action == .local)
    }
}
