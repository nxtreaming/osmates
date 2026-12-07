import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0151 points 4 to 6.
@Suite(.timeLimit(.minutes(1))) struct RemoteDeviceSessionsTests {
    let world = AgentWorld()
    static let laptop = PairedMac(
        id: RemoteDeviceID("mac-0123456789ab")!, name: "Laptop",
        fingerprint: DeviceFingerprint(spki: Data("laptop".utf8)),
        pairedAt: Date(timeIntervalSince1970: 0))
    static let studio = RemoteMac(
        id: RemoteDeviceID("mac-abcdefabcdef")!, name: "Studio",
        fingerprint: DeviceFingerprint(spki: Data("studio".utf8)),
        address: "studio.local", pairedAt: Date(timeIntervalSince1970: 0))
    static let claude = AgentClient(
        key: #"identifier "com.anthropic.claude-code""#, kind: .team, name: "claude-code",
        organization: "Anthropic PBC", reportedName: "Claude Code")
    let store = FakeRemoteStore(
        settings: RemoteSettings(network: true), devices: RemoteDeviceBook(paired: [laptop], reached: [studio]))
    let launcher = FakeRemoteHelperLauncher()

    func remote(
        detached: Duration = .seconds(120), dial: Duration = .seconds(30), keyRequest: Duration = .seconds(10)
    ) -> RemoteSessions {
        let world = world
        return RemoteSessions(
            store: store, access: world.access, launcher: launcher,
            timing: RemoteSessions.Timing(
                detached: detached, poll: .milliseconds(5), wakePause: .milliseconds(10), dial: dial,
                keyRequest: keyRequest),
            now: { world.clock.now }, machineNetworks: { [IPRange("10.77.0.0/24")!] },
            sessionEnded: { await world.supervisor.agentSessionEnded($0) })
    }

    static func hello(
        _ client: AgentClient = claude, profile: AgentProfile = .operator, resuming: RemoteSessionID? = nil
    ) -> RemoteAgentHello {
        RemoteAgentHello(
            credential: .device(laptop.id, DeviceMCPHello(client: client, profile: profile)), era: .stdio,
            resuming: resuming, address: "192.168.1.20:52160")
    }

    @Test func aPairedMacsCommandIsAnAgentSessionOfItsClientOnThisMac() async throws {
        let remote = remote()
        let (session, info, _) = try await remote.open(Self.hello())
        #expect(session.client.key == #"remote:mac-0123456789ab:identifier "com.anthropic.claude-code""#)
        #expect(session.client.name == "claude-code on Laptop" && session.client.kind == .team)
        #expect(session.transport == .device && session.profile == .operator)
        #expect(
            session.remote
                == RemoteOrigin(
                    listener: .device, address: "192.168.1.20:52160", era: .stdio, device: Self.laptop.reference))
        #expect(info.credential == .device(Self.laptop.id, client: Self.claude.key) && info.expiresAt == nil)
        #expect(try await remote.remoteConnections().map(\.client) == ["claude-code on Laptop"])

        // Each command is its own session, as each `osmates mcp` process is.
        let (other, _, _) = try await remote.open(Self.hello())
        #expect(other.id != session.id)

        let guest = AgentClient.guest(of: VirtualMachineID(), named: "dev")
        await #expect(throws: ServiceError.self) { try await remote.open(Self.hello(guest)) }
        let stranger = RemoteAgentHello(
            credential: .device(RemoteDeviceID(), DeviceMCPHello(client: Self.claude, profile: .full)), era: .stdio,
            address: "192.168.1.30:1")
        await #expect(throws: ServiceError.deviceNotAllowed("it isn't paired with this Mac")) {
            try await remote.open(stranger)
        }
    }

    @Test func durationsAreNoLongerThanTheClientsKindAllowsOnTheOtherMac() async throws {
        let remote = remote()
        let adHoc = AgentClient(key: "cdhash:00ff", kind: .adHoc, name: "agent")
        let (session, _, _) = try await remote.open(Self.hello(adHoc))
        #expect(session.client.kind.durations == [.session, .day])
        #expect(throws: AgentAccessError.self) {
            _ = try PermissionGrant.granting(
                [.observe], to: session.client, on: .newMachines, for: .always, at: .now)
        }
    }

    // As revocation ends a token's: its sessions with their leases, and what the person allowed its clients.
    @Test func unpairingEndsSessionsLeasesAndGrants() async throws {
        let remote = remote()
        let machine = try await world.machine()
        try await world.run(machine)
        let (session, _, _) = try await remote.open(Self.hello())
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(session), takingSnapshot: false)
        try await world.grant([.observe], on: .machine("dev"), to: session.client.key, for: .always)
        #expect(try await world.person.permissions().grants.contains { $0.clientKey == session.client.key })

        let gone = try await remote.unpairDevice("Laptop")
        #expect(gone == Self.laptop.reference)
        try await eventually(timeout: .seconds(10)) { await world.access.session(session.id) == nil }
        #expect(try await world.supervisor.info(of: "dev").control == nil)
        #expect(try await !world.person.permissions().grants.contains { $0.clientKey == session.client.key })
        #expect(store.devices?.paired.isEmpty == true)
        await #expect(throws: ServiceError.self) { try await remote.open(Self.hello()) }
    }

    @Test func survivesAHelperRestartFor2Minutes() async throws {
        let remote = remote(detached: .milliseconds(200))
        let (session, _, attachment) = try await remote.open(Self.hello())
        await remote.attachmentEnded(attachment)
        let state = try await remote.helperState(after: nil, waiting: .zero)
        #expect(state.detached.map(\.id) == [session.id.remote])
        #expect(state.detached.first?.era == .stdio && state.detached.first?.profile == .operator)

        let (back, _, _) = try await remote.open(Self.hello(resuming: session.id.remote))
        #expect(back.id == session.id)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await world.access.session(session.id) != nil, "taken back before its 2 minutes")
    }

    @Test func aCutSessionNotTakenBackEndsWithItsLease() async throws {
        let remote = remote(detached: .milliseconds(50))
        let machine = try await world.machine()
        try await world.run(machine)
        let (session, _, attachment) = try await remote.open(Self.hello())
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(session), takingSnapshot: false)
        await remote.attachmentEnded(attachment)
        try await eventually(timeout: .seconds(10)) { await world.access.session(session.id) == nil }
        #expect(try await world.supervisor.info(of: "dev").control == nil)
        await #expect(throws: ServiceError.remoteUnavailable("the session ended")) {
            try await remote.open(Self.hello(resuming: session.id.remote))
        }
    }

    @Test func drainHandsMCPStateOverAndTheNextHelperResumes() async throws {
        let remote = remote()
        let (session, info, attachment) = try await remote.open(Self.hello())
        let handoff = Data(#"{"answered":[],"lines":[],"unread":""}"#.utf8)
        try await remote.handOff([
            RemoteDetachedSession(
                id: info.id, credential: info.credential, era: .stdio, address: "192.168.1.20:52160",
                handoff: handoff, profile: .operator)
        ])
        await remote.attachmentEnded(attachment)
        let kept = try await remote.helperState(after: nil, waiting: .zero).detached
        #expect(kept.first?.handoff == handoff && kept.first?.credential == info.credential)
        let (back, _, _) = try await remote.open(Self.hello(resuming: info.id))
        #expect(back.id == session.id)
    }

    @Test func aHandedSessionOpensInTheNextOsmatesdAsItsClient() async throws {
        let before = remote()
        let machine = try await world.machine()
        try await world.run(machine)
        let (session, info, attachment) = try await before.open(Self.hello(profile: .operator))
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(session), takingSnapshot: false)
        try await world.grant([.observe], on: .machine("dev"), to: session.client.key, for: .always)
        await before.attachmentEnded(attachment)
        let kept = try #require(try await before.helperState(after: nil, waiting: .zero).detached.first)
        #expect(kept.client == Self.claude && kept.profile == .operator)

        let clock = world.clock
        let access = AgentAccess(
            store: world.permissions, identities: world.identities, processes: world.processes,
            presenter: world.presenter, files: world.files, library: world.library,
            commandLineIdentifier: FakeCodeIdentity.commandLineIdentifier, now: { clock.now })
        let supervisor = world.supervisor
        let after = RemoteSessions(
            store: store, access: access, launcher: launcher,
            timing: RemoteSessions.Timing(poll: .milliseconds(5)), now: { clock.now },
            sessionEnded: { await supervisor.agentSessionEnded($0) })
        try await after.handOff([kept])
        let opened = try #require(await access.session(session.id))
        #expect(opened.client == session.client && opened.client.name == "claude-code on Laptop")
        #expect(opened.client.kind == .team && opened.profile == .operator && opened.transport == .device)
        #expect(
            try await PersonAccess(access, machines: world.supervisor).permissions().grants.contains {
                $0.clientKey == opened.client.key
            })
        #expect(try await world.supervisor.info(of: "dev").control != nil, "the lease stays the session's")

        let (back, _, _) = try await after.open(Self.hello(profile: .operator, resuming: info.id))
        #expect(back.id == session.id && back.client == session.client)

        // A hand-over that can't name its client opens nothing as anyone else: the session ends with its lease.
        var nameless = kept
        nameless.client = nil
        let other = RemoteSessions(
            store: store, access: access, launcher: launcher,
            timing: RemoteSessions.Timing(poll: .milliseconds(5)), now: { clock.now },
            sessionEnded: { await supervisor.agentSessionEnded($0) })
        try await after.endRemoteSession(info.id)
        try await eventually(timeout: .seconds(10)) { try await world.supervisor.info(of: "dev").control == nil }
        let (again, againInfo, againAttachment) = try await before.open(Self.hello())
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(again), takingSnapshot: false)
        await before.attachmentEnded(againAttachment)
        nameless.id = againInfo.id
        try await other.handOff([nameless])
        #expect(await access.session(again.id) == nil)
        try await eventually(timeout: .seconds(10)) { try await world.supervisor.info(of: "dev").control == nil }
    }

    @Test func thisNetworkOffEndsThePairedMacsSessionsAndNoTokens() async throws {
        store.saveSettingsQuietly(RemoteSettings(local: true, network: true))
        let remote = remote()
        let token = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let (http, _, _) = try await remote.open(
            RemoteAgentHello(
                credential: .token(RemoteTokenDigest(of: token.secret)), era: .modern, address: "127.0.0.1:1"))
        let (device, _, _) = try await remote.open(Self.hello())
        _ = try await remote.changeRemoteSettings(RemoteSettingsChange(network: false))
        try await eventually(timeout: .seconds(10)) { await world.access.session(device.id) == nil }
        #expect(await world.access.session(http.id) != nil)
        let state = try await remote.helperState(after: nil, waiting: .zero)
        #expect(state.paired.isEmpty && state.machineNetworks.isEmpty && state.pairingUntil == nil)
    }

    // MARK: - The device key

    func keyRequest(_ remote: RemoteSessions) async throws -> DeviceKeyRequest {
        try await eventually(timeout: .seconds(10)) {
            try await remote.helperState(after: nil, waiting: .zero).keyRequest != nil
        }
        return try #require(try await remote.helperState(after: nil, waiting: .zero).keyRequest)
    }

    @Test func aKeyThatNeedsThePersonIsAllowedWithTheSameKeyAndPairings() async throws {
        let remote = remote()
        let fingerprint = DeviceFingerprint(spki: Data("this".utf8))
        _ = try await remote.helperHello(RemoteHelperHello(fingerprint: fingerprint))
        await remote.helperConnected()
        try await remote.reportNetwork(.keyRefused(.needsPermission))
        let refused = try await remote.remoteStatus()
        #expect(refused.deviceKey == .needsPermission && !refused.networkListening)
        #expect(refused.networkProblem == DeviceKeyProblem.needsPermission.reason)

        let asking = Task { try await remote.allowDeviceKey() }
        let again = Task { try await remote.allowDeviceKey() }
        let request = try await keyRequest(remote)
        #expect(request.action == .allow)
        #expect(try await remote.helperState(after: nil, waiting: .zero).thisMac == fingerprint)
        try await remote.deviceKeyDone(request, .ready(fingerprint))
        let allowed = try await asking.value
        _ = try await again.value
        #expect(allowed.deviceKey == nil && allowed.fingerprint == fingerprint)
        #expect(store.devices?.paired == [Self.laptop] && store.devices?.reached.map(\.id) == [Self.studio.id])
        #expect(try await remote.helperState(after: nil, waiting: .zero).keyRequest == nil, "one ask, one dialog")

        try await remote.reportNetwork(.listening)
        #expect(try await remote.remoteStatus().networkListening)
    }

    // The listener serves while Bonjour can't announce it; status says so until macOS lets OSMates on the local
    // network, and not once This Network is off (TN3179).
    @Test func statusSaysWhenMacOSKeepsOSMatesOffTheLocalNetwork() async throws {
        let remote = remote()
        await remote.helperConnected()
        try await remote.reportNetwork(.localNetworkDenied)
        let denied = try await remote.remoteStatus()
        #expect(denied.networkListening && denied.localNetworkDenied && denied.networkProblem == nil)

        try await remote.reportNetwork(.listening)
        #expect(try await !remote.remoteStatus().localNetworkDenied)
        try await remote.reportNetwork(.localNetworkDenied)
        let off = try await remote.changeRemoteSettings(RemoteSettingsChange(network: false))
        #expect(!off.networkListening && !off.localNetworkDenied)
    }

    // The old key goes with every pairing, both ways, and the paired Macs' sessions end with their leases and grants.
    @Test func aNewKeyDropsEveryPairingAndThePairedMacsSessions() async throws {
        let remote = remote()
        let machine = try await world.machine()
        try await world.run(machine)
        let (session, _, _) = try await remote.open(Self.hello())
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(session), takingSnapshot: false)
        try await world.grant([.observe], on: .machine("dev"), to: session.client.key, for: .always)

        let renewing = Task { try await remote.renewDeviceKey() }
        let request = try await keyRequest(remote)
        #expect(request.action == .renew)
        let made = DeviceFingerprint(spki: Data("new".utf8))
        try await remote.deviceKeyDone(request, .ready(made))
        let renewal = try await renewing.value
        #expect(renewal.dropped.map(\.id) == [Self.laptop.id, Self.studio.id])
        #expect(renewal.status.fingerprint == made)
        #expect(store.devices == RemoteDeviceBook(thisMac: made))
        try await eventually(timeout: .seconds(10)) { await world.access.session(session.id) == nil }
        #expect(try await world.supervisor.info(of: "dev").control == nil)
        #expect(try await !world.person.permissions().grants.contains { $0.clientKey == session.client.key })
    }

    @Test func aRefusedOrUnansweredAskChangesNothing() async throws {
        let remote = remote(keyRequest: .milliseconds(100))
        let renewing = Task { try await remote.renewDeviceKey() }
        try await remote.deviceKeyDone(try await keyRequest(remote), .refused(.denied))
        await #expect(throws: ServiceError.self) { try await renewing.value }
        #expect(store.devices?.paired == [Self.laptop])
        #expect(try await remote.remoteStatus().deviceKey == .denied)

        // The dialog may still be open: the person's answer comes later, and the ask says how it stands now.
        let status = try await remote.allowDeviceKey()
        #expect(status.deviceKey == .denied)
        await #expect(throws: ServiceError.remoteUnavailable("osmates-remoted didn't make a new device key in time")) {
            try await remote.renewDeviceKey()
        }
        #expect(store.devices?.paired == [Self.laptop])
    }

    @Test func aMacThatOnlyConnectsOutRecoversItsKeyWithThisNetworkOff() async throws {
        store.saveSettingsQuietly(RemoteSettings())
        let remote = remote()
        let fingerprint = DeviceFingerprint(spki: Data("this".utf8))
        _ = try await remote.helperHello(RemoteHelperHello(fingerprint: fingerprint))
        await remote.helperConnected()
        func dial(_ outcome: RemoteDialOutcome) async throws -> Result<RemoteMacConnection, any Error> {
            let asking = Task { try await remote.connect(RemoteMacRequest(mac: "Studio", route: .events), client: nil) }
            try await eventually(timeout: .seconds(10)) {
                try await !remote.helperState(after: nil, waiting: .zero).dials.isEmpty
            }
            let dial = try #require(try await remote.helperState(after: nil, waiting: .zero).dials.first)
            try await remote.dialed(dial.id, outcome, socket: Pipe().fileHandleForReading)
            return await asking.result.map { $0.connection }
        }

        let refused = try await dial(.keyRefused(.needsPermission))
        #expect(
            throws: ServiceError.remoteUnavailable("\(DeviceKeyProblem.needsPermission.reason): see Settings > Remote")
        ) {
            try refused.get()
        }
        let waiting = try await remote.remoteStatus()
        #expect(!waiting.settings.network && waiting.deviceKey == .needsPermission)
        #expect(waiting.networkProblem == nil && !waiting.networkListening)

        let asking = Task { try await remote.allowDeviceKey() }
        let request = try await keyRequest(remote)
        #expect(try await !remote.helperState(after: nil, waiting: .zero).settings.network)
        try await remote.deviceKeyDone(request, .ready(fingerprint))
        let allowed = try await asking.value
        #expect(allowed.deviceKey == nil && !allowed.settings.network && allowed.fingerprint == fingerprint)

        let denying = Task { try await remote.allowDeviceKey() }
        try await remote.deviceKeyDone(try await keyRequest(remote), .refused(.denied))
        #expect(try await denying.value.deviceKey == .denied)
        _ = try await dial(.connected(session: nil)).get()
        #expect(try await remote.remoteStatus().deviceKey == nil, "the key served the dial")
        #expect(store.devices?.paired == [Self.laptop] && store.devices?.reached.map(\.id) == [Self.studio.id])
    }

    @Test func theProfileThisMacSetsForAPairedMacsClientBoundsItsSessions() async throws {
        let remote = remote()
        let machine = try await world.machine()
        try await world.run(machine)
        let (session, info, attachment) = try await remote.open(Self.hello(profile: .full))
        #expect(session.profile == .full)
        _ = try await world.person.setClientProfile(
            ClientProfileRequest(client: session.client.key, profile: .readOnly))
        try await world.grant([.observe, .execAdmin], on: .machine("dev"), to: session.client.key, for: .always)
        func refusal(_ gate: AgentGate) async -> PermissionDenial.Reason? {
            do {
                _ = try await gate.guest(
                    .startProcess(GuestProcessRequest(["id"]), id: "0123456789abcdef", again: false), in: machine.id)
            } catch ServiceError.notPermitted(let denial) {
                return denial.reason
            } catch {
                Issue.record("not a denial: \(error)")
            }
            return nil
        }

        _ = try await world.gate(session).info(of: "dev")
        #expect(await refusal(world.gate(session)) == .profile(.readOnly))

        await remote.attachmentEnded(attachment)
        let (back, _, _) = try await remote.open(Self.hello(profile: .full, resuming: info.id))
        #expect(back.id == session.id && back.client.key == session.client.key)
        _ = try await world.gate(back).info(of: "dev")
        #expect(await refusal(world.gate(back)) == .profile(.readOnly), "taken back, still read only")
    }

    // MARK: - The pairing window

    @Test func theHostKeepsAKeyOnlyOnceThePersonTypesItsCode() async throws {
        let remote = remote()
        let opened = try await remote.openPairingWindow()
        #expect(opened.open && opened.askingName == nil)
        let state = try await remote.helperState(after: nil, waiting: .zero)
        #expect(state.pairingUntil == opened.expires && state.machineNetworks == [IPRange("10.77.0.0/24")!])

        let fingerprint = DeviceFingerprint(spki: Data("desk".utf8))
        let asking = Task {
            try await remote.askPairing(PairingAsk(name: "Desk", fingerprint: fingerprint, code: "042917"))
        }
        try await eventually(timeout: .seconds(10)) {
            try await remote.pairingStatus(after: nil, waiting: .zero).askingName == "Desk"
        }
        let busy = try await remote.askPairing(PairingAsk(name: "Other", fingerprint: fingerprint, code: "000000"))
        #expect(busy == .refused(.busy), "one Mac at a time")
        #expect(try await remote.typePairingCode("042918") == .wrong(triesLeft: 4))
        #expect(!(store.devices?.paired.contains { $0.fingerprint == fingerprint } ?? true))

        guard case .paired(let mac) = try await remote.typePairingCode("042917") else {
            Issue.record("not paired")
            return
        }
        #expect(try await asking.value == .paired(mac))
        #expect(store.devices?.paired.contains(mac) == true)
        let after = try await remote.pairingStatus(after: nil, waiting: .zero)
        #expect(!after.open && after.paired == mac && after.ended == .paired)
        let next = try await remote.helperState(after: nil, waiting: .zero)
        #expect(next.paired.contains(mac) && next.pairingUntil == nil)

        // The other Mac's person said no: the key goes again.
        try await remote.forgetPairedMac(fingerprint)
        #expect(!(store.devices?.paired.contains { $0.fingerprint == fingerprint } ?? true))
    }

    @Test func aMacThatLeavesGivesTheWindowBackAndAClosedWindowAnswersItsAsk() async throws {
        let remote = remote()
        _ = try await remote.openPairingWindow()
        let first = DeviceFingerprint(spki: Data("one".utf8))
        let leaving = Task { try await remote.askPairing(PairingAsk(name: "One", fingerprint: first, code: "111111")) }
        try await eventually(timeout: .seconds(10)) {
            try await remote.pairingStatus(after: nil, waiting: .zero).askingName == "One"
        }
        try await remote.pairingAskEnded(first)
        #expect(try await leaving.value == .refused(.closed))
        #expect(try await remote.pairingStatus(after: nil, waiting: .zero).open)

        let second = DeviceFingerprint(spki: Data("two".utf8))
        let waiting = Task { try await remote.askPairing(PairingAsk(name: "Two", fingerprint: second, code: "222222")) }
        try await eventually(timeout: .seconds(10)) {
            try await remote.pairingStatus(after: nil, waiting: .zero).askingName == "Two"
        }
        try await remote.closePairingWindow()
        #expect(try await waiting.value == .refused(.closed))
        await #expect(throws: ServiceError.self) {
            store.saveSettingsQuietly(RemoteSettings(network: false))
            _ = try await self.remote(detached: .seconds(1)).openPairingWindow()
        }
    }

    @Test func theOtherMacKeepsTheHostOnceByItsKey() async throws {
        let remote = remote()
        let again = RemoteMac(
            name: "Studio (renamed)", fingerprint: Self.studio.fingerprint, address: "100.64.0.2",
            pairedAt: Date(timeIntervalSince1970: 10))
        let kept = try await remote.rememberRemoteMac(again)
        #expect(kept.id == Self.studio.id && store.devices?.reached == [kept])
        await #expect(throws: ServiceError.self) {
            _ = try await remote.rememberRemoteMac(
                RemoteMac(name: "bad\nname", fingerprint: Self.studio.fingerprint, address: "x", pairedAt: .now))
        }
        #expect(try await remote.unpairDevice(Self.studio.id.rawValue).id == Self.studio.id)
        #expect(store.devices?.reached.isEmpty == true)
    }

    // MARK: - Dials

    @Test func aDialHandsTheHelpersSocketToWhoAsked() async throws {
        let remote = remote()
        let asking = Task {
            try await remote.connect(
                RemoteMacRequest(mac: "Studio", route: .mcp(profile: .readOnly, resuming: nil)), client: Self.claude)
        }
        try await eventually(timeout: .seconds(10)) {
            try await !remote.helperState(after: nil, waiting: .zero).dials.isEmpty
        }
        let dial = try #require(try await remote.helperState(after: nil, waiting: .zero).dials.first)
        #expect(dial.pin == Self.studio.fingerprint && dial.address == "studio.local" && dial.name == "Studio")
        #expect(dial.route == .mcp(DeviceMCPHello(client: Self.claude, profile: .readOnly)))
        #expect(launcher.wakes == 1, "a dial starts the helper")

        let session = RemoteSessionID()
        try await remote.dialed(dial.id, .connected(session: session), socket: Pipe().fileHandleForReading)
        let (connection, _) = try await asking.value
        #expect(connection.session == session && connection.mac?.id == Self.studio.id)
        #expect(try await remote.helperState(after: nil, waiting: .zero).dials.isEmpty)
        #expect(store.devices?.reached.first?.lastSeenAt != nil)

        await #expect(
            throws: ServiceError.notPermitted(
                PermissionDenial(operation: "an agent's session on another Mac", reason: .unidentifiedClient))
        ) {
            _ = try await remote.connect(
                RemoteMacRequest(mac: "Studio", route: .mcp(profile: .full, resuming: nil)), client: nil)
        }
    }

    @Test func aDialFailsWithWhatTheHostSaid() async throws {
        let remote = remote()
        let asking = Task { try await remote.connect(RemoteMacRequest(mac: "Studio", route: .events), client: nil) }
        try await eventually(timeout: .seconds(10)) {
            try await !remote.helperState(after: nil, waiting: .zero).dials.isEmpty
        }
        let dial = try #require(try await remote.helperState(after: nil, waiting: .zero).dials.first)
        try await remote.dialed(
            dial.id,
            .failed(DeviceRefusal(code: "deviceProtocolMismatch", message: "Studio", version: 2)), socket: nil)
        await #expect(throws: ServiceError.deviceProtocolMismatch(update: "Studio")) { _ = try await asking.value }

        // The helper closes what it made when its late answer is refused.
        let unanswered = self.remote(dial: .milliseconds(300))
        let late = Task {
            try await unanswered.connect(RemoteMacRequest(mac: "studio.local:7400", route: .pair), client: nil)
        }
        try await eventually(timeout: .seconds(10)) {
            try await !unanswered.helperState(after: nil, waiting: .zero).dials.isEmpty
        }
        let abandoned = try #require(try await unanswered.helperState(after: nil, waiting: .zero).dials.first)
        await #expect(throws: ServiceError.remoteUnavailable("osmates-remoted didn't reach the other Mac in time")) {
            _ = try await late.value
        }
        #expect(try await unanswered.helperState(after: nil, waiting: .zero).dials.isEmpty)
        await #expect(throws: ServiceError.remoteUnavailable("osmatesd no longer waits for this connection")) {
            try await unanswered.dialed(
                abandoned.id, .connected(session: nil), socket: Pipe().fileHandleForReading)
        }
        await #expect(throws: ServiceError.self) {
            _ = try await unanswered.connect(RemoteMacRequest(mac: "Nowhere", route: .events), client: nil)
        }
    }

    @Test func theHelpersHelloRecordsThisMacsKey() async throws {
        let remote = remote()
        let fingerprint = DeviceFingerprint(spki: Data("this".utf8))
        _ = try await remote.helperHello(RemoteHelperHello(fingerprint: fingerprint))
        #expect(store.devices?.thisMac == fingerprint)
        try await remote.reportNetwork(.failed("port 7331 is held"))
        await remote.helperConnected()
        let status = try await remote.remoteStatus()
        #expect(status.fingerprint == fingerprint && status.networkProblem == "port 7331 is held")
        #expect(status.pairedMacs == 1 && status.reachedMacs == 1 && !status.networkListening)
        try await remote.reportNetwork(.listening)
        #expect(try await remote.remoteStatus().networkListening)
    }

    // With no helper it waits for nothing: a helper that starts takes the state that names it.
    @Test func aNewMachineNetworkWaitsUntilTheRunningHelperClosesItOut() async throws {
        let remote = remote()
        try await remote.machineNetworksChanged()

        await remote.helperConnected()
        _ = try await remote.helperHello(RemoteHelperHello(fingerprint: nil))
        let done = Locked(false)
        let changed = Task {
            try await remote.machineNetworksChanged()
            done.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!done.value, "a helper that is still starting its listener holds the machine too")
        let state = try await remote.helperState(after: nil, waiting: .zero)
        #expect(state.machineNetworks == [IPRange("10.77.0.0/24")!])
        try await remote.reportNetwork(.listening)
        _ = try await remote.helperState(after: state.sequence, waiting: .zero)
        try await changed.value
    }

    // Its listener may still take the network's peers, so the start fails rather than goes on.
    @Test func aHelperThatNeverFollowsFailsTheStart() async throws {
        let unanswered = RemoteSessions(
            store: store, access: world.access, launcher: launcher,
            timing: RemoteSessions.Timing(poll: .milliseconds(5), closeOut: .milliseconds(100)))
        await unanswered.helperConnected()
        try await unanswered.reportNetwork(.listening)
        let started = ContinuousClock.now
        await #expect(throws: ServiceError.self) { try await unanswered.machineNetworksChanged() }
        #expect(ContinuousClock.now - started < .seconds(5), "it holds a start 100 ms")

        _ = try await unanswered.changeRemoteSettings(RemoteSettingsChange(network: false))
        try await unanswered.machineNetworksChanged()
    }

    // The end of a connection an unpairing closed is recorded as the Mac it began as, once.
    @Test func aConnectionsEndIsTheMacItBeganAsAfterAnUnpairing() async throws {
        let remote = remote()
        let begun = try await remote.deviceConnection(Self.laptop.id, route: .events, address: "a:1", opened: true)
        _ = try await remote.unpairDevice("Laptop")
        let ended = try await remote.deviceConnection(Self.laptop.id, route: .events, address: "a:1", opened: false)
        #expect(begun == Self.laptop.reference && ended == Self.laptop.reference)
        await #expect(throws: ServiceError.self) {
            _ = try await remote.deviceConnection(Self.laptop.id, route: .events, address: "a:1", opened: false)
        }
        await #expect(throws: ServiceError.self) {
            _ = try await remote.deviceConnection(Self.laptop.id, route: .events, address: "a:2", opened: true)
        }
    }
}
