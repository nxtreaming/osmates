import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// Settings > Remote > On This Mac: Local's switch, its URL, and tokens made, shown once and revoked (ADR-0150 point 6).
@MainActor @Suite(.timeLimit(.minutes(1))) struct RemoteSettingsModelTests {
    let service = FakeRemoteService()

    @Test func localIsOffUntilThePersonTurnsItOn() async {
        let model = RemoteSettingsModel(service: service, devices: FakeRemoteDeviceService())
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

    // Add a Passkey… waits for the listener to serve, and its link goes with the sheet (ADR-0174).
    @Test func aPasskeysLinkNeedsTheTailnetBrowserServing() async throws {
        let passkeys = FakeRemotePasskeyService()
        let model = RemoteSettingsModel(service: service, devices: FakeRemoteDeviceService(), passkeys: passkeys)
        await model.reload()
        #expect(!model.isTailnetOn && !model.canAddPasskey)
        await model.setTailnet(true)
        #expect(model.isTailnetOn && model.tailnet == .off && !model.canAddPasskey)
        let site = try #require(TailnetName("studio.tail1234.ts.net"))
        await service.report(tailnet: .serving(site))
        await model.reload()
        #expect(model.canAddPasskey && model.tailnet.url == "https://studio.tail1234.ts.net:7332/")
        #expect(await model.invitePasskey())
        #expect(model.invite?.link.hasPrefix("https://studio.tail1234.ts.net:7332/passkeys/new#") == true)
        model.forgetInvite()
        #expect(model.invite == nil)

        await passkeys.refuse(.remoteUnavailable("it isn't serving yet"))
        #expect(await model.invitePasskey() == false)
        #expect(model.failure?.action == .invite)
        await model.setTailnet(false)
        #expect(!model.isTailnetOn && !model.canAddPasskey)
    }

    // Cloud Clients need the tailnet browser; each allowed client is listed with Revoke… (ADR-0194).
    @Test func cloudClientsNeedTheTailnetBrowserAndListTheirGrants() async throws {
        let grant = CloudGrant(
            client: CloudClientFacts(
                clientID: "osmc-0123456789abcdef0123456789abcdef", name: "Claude", redirectHost: "claude.ai",
                documentHost: nil, localhostOnly: false),
            profile: .operator, approvedWith: "iPhone", createdAt: .now, expiresAt: .now.addingTimeInterval(86400))
        let cloud = FakeCloudClientService(grants: [grant])
        let model = RemoteSettingsModel(service: service, devices: FakeRemoteDeviceService(), cloud: cloud)
        await model.reload()
        #expect(!model.isCloudOn && !model.canTurnCloudOn && model.grants == [grant])
        await model.setTailnet(true)
        #expect(model.canTurnCloudOn)
        await model.setCloudClients(true)
        #expect(model.isCloudOn && model.cloud == .off)
        await model.revoke(grant)
        #expect(cloud.revoked == [grant.id] && model.grants.isEmpty)
        await model.setTailnet(false)
        #expect(!model.isCloudOn)
    }

    @Test func theOpenPaneFollowsOsmatesd() async throws {
        let model = RemoteSettingsModel(service: service, devices: FakeRemoteDeviceService())
        let following = Task { await model.follow(every: .milliseconds(20)) }
        defer { following.cancel() }
        await model.setLocal(true)
        #expect(model.isHelperMissing)

        await service.helperStarted()
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { !model.isHelperMissing }
        let made = try await service.createRemoteToken(RemoteTokenRequest(name: "cli"))
        await service.connect(
            RemoteConnection(
                session: "remote:" + RemoteSessionID().rawValue, client: "cli", token: made.token.id, era: .modern,
                address: "127.0.0.1:52144", reportedName: nil, startedAt: .now, attached: true))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            model.tokens.map(\.name) == ["cli"] && model.connections(of: made.token).count == 1
        }
        _ = try await service.changeRemoteSettings(RemoteSettingsChange(local: false))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) {
            !model.isLocalOn && model.connections.isEmpty
        }
    }

    // Cancel while osmatesd makes the token. The token goes, and its secret never shows on the next sheet.
    @Test func aTokenMadeAfterTheSheetClosedIsRevokedAndNeverShown() async throws {
        let model = RemoteSettingsModel(service: service, devices: FakeRemoteDeviceService())
        await service.holdCreates()
        let making = Task { await model.createToken(named: "scripts", profile: .operator, days: nil) }
        let deadline = ContinuousClock.now + .seconds(10)
        while await service.waitingCreates == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await service.waitingCreates == 1)

        model.forgetCreated()
        await service.releaseCreates()

        #expect(await making.value == false)
        #expect(model.created == nil && model.failure == nil)
        #expect(await service.tokens.isEmpty && model.tokens.isEmpty)
        #expect(await model.createToken(named: "ci", profile: .readOnly, days: nil))
        #expect(model.created?.token.name == "ci")
    }

    // The revoke after that Cancel fails: the alert says so, and the token stays listed to revoke, its secret unseen.
    @Test func aLateTokenThatCannotBeRevokedSaysSo() async throws {
        let model = RemoteSettingsModel(service: service, devices: FakeRemoteDeviceService())
        await service.holdCreates()
        let making = Task { await model.createToken(named: "scripts", profile: .operator, days: nil) }
        let deadline = ContinuousClock.now + .seconds(10)
        while await service.waitingCreates == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await service.waitingCreates == 1)

        model.forgetCreated()
        await service.failingRevokes(.storageFailed("Remote's tokens cannot be saved"))
        await service.releaseCreates()

        #expect(await making.value == false)
        #expect(model.created == nil && model.failure?.action == .revoke && model.problem == nil)
        #expect(model.tokens.map(\.name) == ["scripts"])

        await service.failingRevokes(nil)
        await model.revoke(try #require(model.tokens.first))
        #expect(model.tokens.isEmpty)
        #expect(await service.tokens.isEmpty)
    }

    // Each pane loaded before the other's change (ADR-0150 point 6).
    @Test func twoPanesTurningDifferentSwitchesKeepBoth() async {
        let first = RemoteSettingsModel(service: service, devices: FakeRemoteDeviceService())
        let second = RemoteSettingsModel(service: service, devices: FakeRemoteDeviceService())
        await first.reload()
        await second.reload()

        await first.setLocal(true)
        await second.setNetwork(true)

        #expect(await service.status.settings == RemoteSettings(local: true, network: true))
        #expect(second.isLocalOn && second.isNetworkOn && first.failure == nil && second.failure == nil)
    }

    // `osmates remote set local off` after the pane loaded both on (ADR-0150 point 6).
    @Test func aStaleToggleLeavesTheCommandLinesChange() async throws {
        _ = try await service.changeRemoteSettings(RemoteSettingsChange(local: true, network: true))
        let model = RemoteSettingsModel(service: service, devices: FakeRemoteDeviceService())
        await model.reload()
        #expect(model.isLocalOn && model.isNetworkOn)

        _ = try await service.changeRemoteSettings(RemoteSettingsChange(local: false))
        await model.setNetwork(false)

        #expect(await service.status.settings == RemoteSettings())
        #expect(!model.isLocalOn && !model.isNetworkOn)
    }

    @Test func aTokensSecretIsShownOnceThenForgotten() async throws {
        let model = RemoteSettingsModel(service: service, devices: FakeRemoteDeviceService())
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
        let model = RemoteSettingsModel(service: service, devices: FakeRemoteDeviceService())
        await model.createToken(named: "ci", profile: .operator, days: 7)
        let token = try #require(model.tokens.first)
        await service.connect(
            RemoteConnection(
                session: "remote:" + RemoteSessionID().rawValue, client: "ci", token: token.id, era: .modern,
                address: "127.0.0.1:52144", reportedName: "Claude Code", startedAt: .now, attached: true))
        await model.reload()
        #expect(model.connections(of: token).count == 1)

        await model.revoke(token)
        #expect(model.tokens.isEmpty && model.connections.isEmpty && model.failure == nil)
    }

    @Test func aFailedLoadSaysWhyAndAFailedChangeAlerts() async {
        await service.failing(.remoteUnavailable("this osmatesd serves no Remote"))
        let model = RemoteSettingsModel(service: service, devices: FakeRemoteDeviceService())
        await model.reload()
        #expect(model.problem != nil)
        await model.setLocal(true)
        #expect(model.failure?.action == .local)
    }

    // This Network's switch, what osmates-remoted reports of it, and the paired Macs with Unpair (ADR-0151).
    @Test func turningOnEachPartShowsItsState() async throws {
        let laptop = PairedMac(
            name: "Laptop", fingerprint: DeviceFingerprint(spki: Data("laptop".utf8)), pairedAt: .now)
        let devices = FakeRemoteDeviceService(devices: RemoteDevices(thisMac: nil, paired: [laptop], reached: []))
        let model = RemoteSettingsModel(service: service, devices: devices)
        await model.reload()
        #expect(!model.isNetworkOn && model.devices.paired == [laptop])

        await model.setNetwork(true)
        #expect(model.isNetworkOn && model.isHelperMissing && !model.isNetworkListening)
        let fingerprint = DeviceFingerprint(spki: Data("this".utf8))
        await service.helperStarted()
        await service.report(fingerprint: fingerprint)
        await model.reload()
        #expect(model.isNetworkListening && model.fingerprint == fingerprint && !model.isLocalOn)
        #expect(!model.isLocalNetworkDenied)

        await service.reportLocalNetworkDenied()
        await model.reload()
        #expect(model.isNetworkListening && model.isLocalNetworkDenied)

        await service.report(fingerprint: fingerprint, problem: "port 7331 is held")
        await model.reload()
        #expect(model.networkProblem == "port 7331 is held")

        await model.unpair(laptop.id)
        #expect(model.devices.paired.isEmpty && model.failure == nil)
        #expect(await devices.unpaired == [laptop.id.rawValue])
        await model.unpair(laptop.id)
        #expect(model.failure?.action == .unpair)
        await model.setNetwork(false)
        #expect(!model.isNetworkOn && !model.isNetworkListening && !model.isLocalNetworkDenied)
    }

    // After an update the key needs the person: Allow… is offered, and New Device Key… too once the keychain was told
    // no; a new key unpairs every Mac (ADR-0151).
    @Test func aKeyThatNeedsThePersonOffersAllowThenANewKey() async throws {
        let fingerprint = DeviceFingerprint(spki: Data("this".utf8))
        let laptop = PairedMac(
            name: "Laptop", fingerprint: DeviceFingerprint(spki: Data("laptop".utf8)), pairedAt: .now)
        _ = try await service.changeRemoteSettings(RemoteSettingsChange(network: true))
        await service.helperStarted()
        await service.report(fingerprint: fingerprint, key: .needsPermission)
        let devices = FakeRemoteDeviceService(
            devices: RemoteDevices(thisMac: fingerprint, paired: [laptop], reached: []))
        let model = RemoteSettingsModel(service: service, devices: devices)
        await model.reload()
        #expect(model.keyProblem == .needsPermission && model.offersAllow && !model.offersNewKey)

        await model.allowKey()
        #expect(await devices.keyAsks == [.allow] && !model.isAskingForKey && model.failure == nil)
        #expect(model.devices.paired == [laptop], "the key and its pairings stay")

        await service.report(fingerprint: fingerprint, key: .denied)
        await model.reload()
        #expect(model.offersAllow && model.offersNewKey)
        await model.newKey()
        #expect(await devices.keyAsks == [.allow, .renew] && model.devices.paired.isEmpty)

        await devices.setKeyOutcome(.refused(.unreadable))
        await model.newKey()
        #expect(model.failure?.action == .newKey)
    }

    // An outgoing connection must offer Allow… for a key problem even with This Network off (ADR-0151).
    @Test func aKeyThatNeedsThePersonIsOfferedWithThisNetworkOff() async throws {
        let fingerprint = DeviceFingerprint(spki: Data("this".utf8))
        let studio = RemoteMac(
            name: "Studio", fingerprint: DeviceFingerprint(spki: Data("studio".utf8)), address: "studio.local",
            pairedAt: .now)
        await service.report(fingerprint: fingerprint, key: .needsPermission)
        let devices = FakeRemoteDeviceService(
            devices: RemoteDevices(thisMac: fingerprint, paired: [], reached: [studio]))
        let model = RemoteSettingsModel(service: service, devices: devices)
        await model.reload()
        #expect(!model.isNetworkOn && model.keyProblem == .needsPermission && model.offersAllow)
        await model.allowKey()
        #expect(await devices.keyAsks == [.allow] && model.failure == nil)
        #expect(model.devices.reached == [studio], "the key and the Mac it reaches stay")
    }
}
