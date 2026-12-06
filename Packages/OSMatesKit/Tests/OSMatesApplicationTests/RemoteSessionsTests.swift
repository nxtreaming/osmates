import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0150 points 6 to 9.
@Suite(.timeLimit(.minutes(1))) struct RemoteSessionsTests {
    let world = AgentWorld()
    let store = FakeRemoteStore(settings: RemoteSettings(local: true))
    let launcher = FakeRemoteHelperLauncher()
    let ended = Locked<[AgentSessionID]>([])

    func remote(
        store: FakeRemoteStore? = nil, detached: Duration = .seconds(120), access: AgentAccess? = nil,
        clock: any Clock<Duration> = ContinuousClock()
    ) -> RemoteSessions {
        let (supervisor, ended) = (world.supervisor, ended)
        return RemoteSessions(
            store: store ?? self.store, access: access ?? world.access, launcher: launcher,
            timing: RemoteSessions.Timing(
                detached: detached, poll: .milliseconds(5), wakePause: .milliseconds(10), wakeEvery: .seconds(10),
                expiryCheck: .milliseconds(20)),
            clock: clock, now: { world.clock.now },
            sessionEnded: { id in
                ended.withLock { $0.append(id) }
                await supervisor.agentSessionEnded(id)
            })
    }

    // A restarted osmatesd's: the same files, none of the sessions.
    func restartedAccess() -> AgentAccess {
        let clock = world.clock
        return AgentAccess(
            store: world.permissions, identities: world.identities, processes: world.processes,
            presenter: world.presenter, files: world.files, library: world.library,
            commandLineIdentifier: FakeCodeIdentity.commandLineIdentifier, now: { clock.now })
    }

    // The next osmatesd, whose supervisor found the session holding a lease.
    func restarted(
        _ id: RemoteSessionID, of session: AgentSession, detached: Duration = .seconds(120),
        clock: any Clock<Duration> = ContinuousClock()
    ) async -> (RemoteSessions, AgentAccess) {
        let access = restartedAccess()
        let after = remote(
            store: FakeRemoteStore(settings: RemoteSettings(local: true), book: store.book), detached: detached,
            access: access, clock: clock)
        await after.keep(id, clientKey: session.client.key)
        return (after, access)
    }

    // An older client's session of token ci that holds dev's lease, in the osmatesd before a restart.
    func aHolder() async throws -> (RemoteTokenCreated, AgentSession, RemoteAgentSession) {
        let before = remote()
        let machine = try await world.machine()
        try await world.run(machine)
        let made = try await before.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let (session, info, _) = try await before.open(hello(made.secret, era: .legacy))
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(session), takingSnapshot: false)
        return (made, session, info)
    }

    func hello(
        _ secret: String, era: RemoteEra = .modern, resuming: RemoteSessionID? = nil
    ) -> RemoteAgentHello {
        RemoteAgentHello(
            credential: .token(RemoteTokenDigest(of: secret)), era: era, resuming: resuming, address: "127.0.0.1:52144",
            reportedName: "Claude Code")
    }

    @Test func tokensAreShownOnceListedWithoutTheirSecretAndHashedAtRest() async throws {
        let remote = remote()
        let created = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci", profile: .readOnly, days: 30))

        #expect(RemoteTokenSecret(created.secret) != nil)
        #expect(created.token.expiresAt == world.clock.now.addingTimeInterval(30 * 24 * 60 * 60))
        #expect(try await remote.remoteTokens() == [created.token])
        #expect(!store.storedTokens.contains(created.secret))
        #expect(store.book?.tokens.first?.digest == RemoteTokenDigest(of: created.secret))
        #expect(try await remote.remoteStatus().tokens == 1)

        await #expect(throws: ServiceError.invalidInput(RemoteTokenProblem.nameTaken("ci").description)) {
            try await remote.createRemoteToken(RemoteTokenRequest(name: "ci"))
        }
        try await remote.revokeRemoteToken("ci")
        #expect(try await remote.remoteTokens().isEmpty && store.book?.tokens.isEmpty == true)
        await #expect(throws: ServiceError.invalidInput(RemoteTokenProblem.noSuchToken("ci").description)) {
            try await remote.revokeRemoteToken("ci")
        }
    }

    // ADR-0150 point 8.
    @Test func aSessionPerTokenForModernClientsAndPerMCPSessionForOlderOnes() async throws {
        let remote = remote()
        let made = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let other = try await remote.createRemoteToken(RemoteTokenRequest(name: "cd"))

        let (first, info, _) = try await remote.open(hello(made.secret))
        let (again, _, _) = try await remote.open(hello(made.secret))
        let (theirs, _, _) = try await remote.open(hello(other.secret))
        #expect(again.id == first.id && theirs.id != first.id)
        #expect(first.transport == .http && first.client.kind == .remote && first.profile == .operator)
        #expect(first.client.key == "remote:" + made.token.id.rawValue && first.client.reportedName == "Claude Code")
        #expect(first.remote == RemoteOrigin(listener: .local, address: "127.0.0.1:52144", era: .modern))
        #expect(info.credential == .token(made.token.id) && info.era == .modern)

        let (older, olderInfo, _) = try await remote.open(hello(made.secret, era: .legacy))
        let (another, _, _) = try await remote.open(hello(made.secret, era: .legacy))
        #expect(older.id != first.id && another.id != older.id)
        let (back, _, _) = try await remote.open(hello(made.secret, era: .legacy, resuming: olderInfo.id))
        #expect(back.id == older.id)
        #expect(try await remote.remoteConnections().count == 4)
        #expect(try await remote.remoteTokens().first?.lastUsedAt == world.clock.now)

        await #expect(throws: ServiceError.remoteUnavailable("the session ended")) {
            try await remote.open(hello(made.secret, era: .legacy, resuming: info.id))
        }
    }

    @Test func refusesTokensItDoesNotKnowAndEverythingWhileLocalIsOff() async throws {
        let remote = remote()
        let made = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci", days: 1))
        await #expect(throws: ServiceError.remoteTokenRefused) {
            try await remote.open(hello(RemoteTokenSecret.make().text))
        }
        world.clock.advance(minutes: 24 * 60)
        await #expect(throws: ServiceError.remoteTokenRefused) { try await remote.open(hello(made.secret)) }

        _ = try await remote.changeRemoteSettings(RemoteSettingsChange(local: false))
        let fresh = try await remote.createRemoteToken(RemoteTokenRequest(name: "fresh"))
        await #expect(throws: ServiceError.remoteUnavailable("Local is off on this Mac")) {
            try await remote.open(hello(fresh.secret))
        }
    }

    // ADR-0150 point 6.
    @Test func changesOfDifferentSwitchesAtOnceBothStay() async throws {
        let store = FakeRemoteStore()
        let remote = remote(store: store)

        async let local = remote.changeRemoteSettings(RemoteSettingsChange(local: true))
        async let network = remote.changeRemoteSettings(RemoteSettingsChange(network: true))
        _ = try await (local, network)

        #expect(try await remote.remoteStatus().settings == RemoteSettings(local: true, network: true))
        #expect(store.settings == RemoteSettings(local: true, network: true))
    }

    // The command line turns Local off after the app read both on; the app then turns This Network off (ADR-0150).
    @Test func aStaleToggleOfOneSwitchLeavesTheOtherAsChangedElsewhere() async throws {
        let store = FakeRemoteStore(settings: RemoteSettings(local: true, network: true))
        let remote = remote(store: store)
        let made = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let (session, _, _) = try await remote.open(hello(made.secret))
        let seen = try await remote.remoteStatus().settings

        _ = try await remote.changeRemoteSettings(RemoteSettingsChange(local: false))
        _ = try await remote.changeRemoteSettings(RemoteSettingsChange(network: !seen.network))

        #expect(try await remote.remoteStatus().settings == RemoteSettings())
        #expect(store.settings == RemoteSettings())
        #expect(await world.access.session(session.id) == nil)
        await #expect(throws: ServiceError.remoteUnavailable("Local is off on this Mac")) {
            try await remote.open(hello(made.secret))
        }
    }

    // Revoking a token or turning Local off ends its sessions, and their leases with them (ADR-0150 point 9).
    @Test func revocationAndLocalOffEndSessionsAndTheirLeases() async throws {
        let remote = remote()
        let machine = try await world.machine()
        try await world.run(machine)
        let made = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let (session, _, _) = try await remote.open(hello(made.secret))
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(session), takingSnapshot: false)
        #expect(try await world.supervisor.info(of: "dev").control?.holder.session == session.id)

        try await remote.revokeRemoteToken(made.token.id.rawValue)
        #expect(try await world.supervisor.info(of: "dev").control == nil)
        #expect(await world.access.session(session.id) == nil)
        #expect(try await remote.remoteConnections().isEmpty)

        let next = try await remote.createRemoteToken(RemoteTokenRequest(name: "next"))
        let (later, _, _) = try await remote.open(hello(next.secret))
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(later), takingSnapshot: false)
        _ = try await remote.changeRemoteSettings(RemoteSettingsChange(local: false))
        #expect(try await world.supervisor.info(of: "dev").control == nil)
        #expect(await world.access.session(later.id) == nil)
    }

    // ADR-0150 point 9.
    @Test func survivesAHelperRestartFor2Minutes() async throws {
        let remote = remote(detached: .milliseconds(300))
        let made = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let (session, info, attachment) = try await remote.open(hello(made.secret))

        await remote.attachmentEnded(attachment)
        #expect(try await remote.remoteConnections().first?.attached == false)
        let (back, _, again) = try await remote.open(hello(made.secret, resuming: info.id))
        #expect(back.id == session.id)
        #expect(try await remote.remoteConnections().first?.attached == true)
        await remote.attachmentEnded(attachment)
        #expect(try await remote.remoteConnections().first?.attached == true, "an earlier XPC session changes nothing")

        await remote.attachmentEnded(again)
        try await eventually(timeout: .seconds(10)) { try await remote.remoteConnections().isEmpty }
        #expect(await world.access.session(session.id) == nil)
    }

    // ADR-0150 point 9.
    @Test func drainHandsMCPStateOverAndTheNextHelperResumes() async throws {
        let before = remote()
        let machine = try await world.machine()
        try await world.run(machine)
        let made = try await before.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let (session, info, _) = try await before.open(hello(made.secret, era: .legacy))
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(session), takingSnapshot: false)

        let (after, access) = await restarted(info.id, of: session)
        let handoff = Data(#"{"answered":[],"lines":[],"unread":""}"#.utf8)
        try await after.handOff([
            RemoteDetachedSession(
                id: info.id, credential: .token(made.token.id), era: .legacy, address: "127.0.0.1:52200",
                mcpSession: "abc",
                handoff: handoff)
        ])
        let state = try await after.helperHello(RemoteHelperHello(fingerprint: nil))
        #expect(state.open == [info.id])
        #expect(state.detached.map(\.mcpSession) == ["abc"] && state.detached.first?.handoff == handoff)
        let handed = RemoteOrigin(listener: .local, address: "127.0.0.1:52200", era: .legacy)
        #expect(await access.session(session.id)?.remote == handed)
        let listed = try #require(try await after.remoteConnections().first)
        #expect(listed.era == .legacy && listed.address == "127.0.0.1:52200" && !listed.attached)

        let (back, backInfo, _) = try await after.open(hello(made.secret, era: .legacy, resuming: info.id))
        #expect(back.id == session.id && backInfo.profile == made.token.profile && backInfo.era == .legacy)
        #expect(back.remote == handed, "the audit's opening reads it")
        #expect(try await world.supervisor.info(of: "dev").control?.holder.session == session.id)
        #expect(try await after.helperHello(RemoteHelperHello(fingerprint: nil)).detached.isEmpty, "taken back")
    }

    // A helper that outlived osmatesd takes its older client's session back without a hand-over.
    @Test func aRecoveredHolderTakesTheEraAndAddressOfTheHelloThatTakesItBack() async throws {
        let before = remote()
        let machine = try await world.machine()
        try await world.run(machine)
        let made = try await before.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let (session, info, _) = try await before.open(hello(made.secret, era: .legacy))
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(session), takingSnapshot: false)

        let (after, access) = await restarted(info.id, of: session)
        let state = try await after.helperHello(RemoteHelperHello(fingerprint: nil))
        #expect(state.open == [info.id] && state.detached.isEmpty)
        #expect(try await after.remoteConnections().isEmpty, "listed once its era and address are known")
        #expect(await access.session(session.id) == nil)

        let (back, backInfo, _) = try await after.open(hello(made.secret, era: .legacy, resuming: info.id))
        let origin = RemoteOrigin(listener: .local, address: "127.0.0.1:52144", era: .legacy)
        #expect(back.id == session.id && back.remote == origin && backInfo.era == .legacy)
        #expect(back.client.reportedName == "Claude Code")
        #expect(await access.session(session.id)?.remote == origin)
        let listed = try #require(try await after.remoteConnections().first)
        #expect(listed.era == .legacy && listed.address == "127.0.0.1:52144" && listed.attached)
        #expect(try await world.supervisor.info(of: "dev").control?.holder.session == session.id)
    }

    // After the helper's restart as well as osmatesd's, a 2026-07-28 client comes back with its token alone.
    @Test func aModernClientTakesItsRecoveredHolderBackWithItsToken() async throws {
        let before = remote()
        let made = try await before.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let (session, info, _) = try await before.open(hello(made.secret))
        let (after, access) = await restarted(info.id, of: session)

        let (back, backInfo, _) = try await after.open(hello(made.secret))
        let origin = RemoteOrigin(listener: .local, address: "127.0.0.1:52144", era: .modern)
        #expect(back.id == session.id && backInfo.era == .modern)
        #expect(await access.session(session.id)?.remote == origin)
        #expect(try await after.remoteConnections().map(\.address) == ["127.0.0.1:52144"])
    }

    @Test func aRecoveredHolderIsItsTokensAndEndsIn2MinutesWithItsLease() async throws {
        let before = remote()
        let machine = try await world.machine()
        try await world.run(machine)
        let made = try await before.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let other = try await before.createRemoteToken(RemoteTokenRequest(name: "cd"))
        let (session, info, _) = try await before.open(hello(made.secret, era: .legacy))
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(session), takingSnapshot: false)

        let (after, _) = await restarted(info.id, of: session, detached: .milliseconds(300))
        await #expect(throws: ServiceError.remoteUnavailable("the session ended")) {
            try await after.open(hello(other.secret, era: .legacy, resuming: info.id))
        }
        let (_, theirs, _) = try await after.open(hello(other.secret))
        #expect(theirs.id != info.id)
        try await after.handOff([
            RemoteDetachedSession(id: info.id, credential: .token(other.token.id), era: .modern, address: "")
        ])
        #expect(try await after.helperHello(RemoteHelperHello(fingerprint: nil)).open == [info.id, theirs.id])
        #expect(try await world.supervisor.info(of: "dev").control?.holder.session == session.id)

        try await eventually(timeout: .seconds(10)) { try await world.supervisor.info(of: "dev").control == nil }
        #expect(try await after.helperHello(RemoteHelperHello(fingerprint: nil)).open == [theirs.id])
        #expect(ended.value.contains(session.id))
    }

    @Test func aHolderWhoseTokenWentEndsAtOnce() async throws {
        let before = remote()
        let machine = try await world.machine()
        try await world.run(machine)
        let made = try await before.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let (session, info, _) = try await before.open(hello(made.secret))
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(session), takingSnapshot: false)

        let after = remote(store: FakeRemoteStore(settings: RemoteSettings(local: true)))
        await after.keep(info.id, clientKey: session.client.key)
        #expect(try await world.supervisor.info(of: "dev").control == nil)
        #expect(try await after.remoteConnections().isEmpty)
    }

    @Test func turningLocalOnWakesTheHelperAndItsWaitsSeeTheChange() async throws {
        let remote = remote(store: FakeRemoteStore())
        await remote.start()
        #expect(launcher.wakes == 0, "nothing is on")
        let state = try await remote.helperHello(RemoteHelperHello(fingerprint: nil))
        #expect(!state.settings.local)

        let waiting = Task { try await remote.helperState(after: state.sequence, waiting: .seconds(20)) }
        let status = try await remote.changeRemoteSettings(RemoteSettingsChange(local: true))
        #expect(status.settings.local && status.url == "http://127.0.0.1:7330/mcp")
        #expect(launcher.wakes == 1)
        let changed = try await waiting.value
        #expect(changed.settings.local && changed.sequence > state.sequence)

        // A helper gone while Local is on is started again.
        await remote.helperConnected()
        await remote.helperEnded()
        #expect(launcher.wakes == 2)
    }

    // ADR-0150 point 7.
    @Test func anExpiredTokenEndsItsSessionsAndTheirLeases() async throws {
        let remote = remote()
        let machine = try await world.machine()
        try await world.run(machine)
        let made = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci", days: 1))
        let (session, info, _) = try await remote.open(hello(made.secret))
        let (older, olderInfo, _) = try await remote.open(hello(made.secret, era: .legacy))
        #expect(info.expiresAt == made.token.expiresAt && olderInfo.expiresAt == made.token.expiresAt)
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(session), takingSnapshot: false)
        let state = try await remote.helperHello(RemoteHelperHello(fingerprint: nil))

        world.clock.advance(minutes: 24 * 60)
        #expect(try await remote.helperState(after: state.sequence, waiting: .seconds(5)).sequence > state.sequence)
        try await eventually(timeout: .seconds(10)) {
            try await remote.helperHello(RemoteHelperHello(fingerprint: nil)).open.isEmpty
        }
        #expect(await world.access.session(session.id) == nil)
        #expect(await world.access.session(older.id) == nil)
        #expect(try await world.supervisor.info(of: "dev").control == nil)
        #expect(Set(ended.value) == [session.id, older.id])
        await #expect(throws: ServiceError.remoteTokenRefused) { try await remote.open(hello(made.secret)) }
    }

    // ADR-0150 point 7: the helper asks for a request whose session is gone.
    @Test func aTokenIsCheckedWithoutASession() async throws {
        let remote = remote()
        let expiring = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci", days: 1))
        let lasting = try await remote.createRemoteToken(RemoteTokenRequest(name: "cd"))
        func check(_ secret: String) async throws {
            try await remote.checkRemoteToken(RemoteTokenDigest(of: secret))
        }

        try await check(expiring.secret)
        await #expect(throws: ServiceError.remoteTokenRefused) { try await check(RemoteTokenSecret.make().text) }
        world.clock.advance(minutes: 24 * 60)
        await #expect(throws: ServiceError.remoteTokenRefused) { try await check(expiring.secret) }
        try await check(lasting.secret)
        try await remote.revokeRemoteToken("cd")
        await #expect(throws: ServiceError.remoteTokenRefused) { try await check(lasting.secret) }
        _ = try await remote.changeRemoteSettings(RemoteSettingsChange(local: false))
        await #expect(throws: ServiceError.remoteUnavailable("Local is off on this Mac")) {
            try await check(expiring.secret)
        }
        #expect(try await remote.helperHello(RemoteHelperHello(fingerprint: nil)).open.isEmpty, "a check opens nothing")
    }

    @Test func aRevocationOrLocalOffWhileASessionOpensEndsIt() async throws {
        let remote = remote()
        let made = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let revoked = try await world.permissions.withSavesHeld {
            let revoked = Task { try await remote.open(hello(made.secret)) }
            try await eventually(timeout: .seconds(10)) { world.permissions.savesWaiting == 1 }
            try await remote.revokeRemoteToken("ci")
            return revoked
        }
        await #expect(throws: ServiceError.remoteTokenRefused) { try await revoked.value }

        let next = try await remote.createRemoteToken(RemoteTokenRequest(name: "next"))
        let switchedOff = try await world.permissions.withSavesHeld {
            let switchedOff = Task { try await remote.open(hello(next.secret)) }
            try await eventually(timeout: .seconds(10)) { world.permissions.savesWaiting == 1 }
            _ = try await remote.changeRemoteSettings(RemoteSettingsChange(local: false))
            return switchedOff
        }
        await #expect(throws: ServiceError.remoteUnavailable("Local is off on this Mac")) {
            try await switchedOff.value
        }

        #expect(try await remote.remoteConnections().isEmpty)
        #expect(try await remote.helperHello(RemoteHelperHello(fingerprint: nil)).open.isEmpty)
        #expect(ended.value.count == 2)
        for id in ended.value {
            #expect(await world.access.session(id) == nil)
        }
    }

    // As for a session that opens: one handed over while its token is revoked is not taken back.
    @Test func aRevocationWhileAHandedSessionComesBackEndsIt() async throws {
        let before = remote()
        let made = try await before.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let (_, info, _) = try await before.open(hello(made.secret, era: .legacy))
        try await before.endRemoteSession(info.id)
        let after = remote(store: FakeRemoteStore(settings: RemoteSettings(local: true), book: store.book))

        let handing = try await world.permissions.withSavesHeld {
            let handing = Task {
                try await after.handOff([
                    RemoteDetachedSession(
                        id: info.id, credential: .token(made.token.id), era: .legacy, address: "127.0.0.1:52144",
                        mcpSession: "abc")
                ])
            }
            try await eventually(timeout: .seconds(10)) { world.permissions.savesWaiting == 1 }
            try await after.revokeRemoteToken("ci")
            return handing
        }
        try await handing.value
        #expect(try await after.helperHello(RemoteHelperHello(fingerprint: nil)).open.isEmpty)
        #expect(await world.access.session(.remote(info.id)) == nil)
    }

    // The supervisor tells of a holder again while a hello takes it back: the id stays that hello's.
    @Test func aHolderFoundAgainWhileAHelloTakesItBackIsKeptOnce() async throws {
        let (made, session, info) = try await aHolder()
        let (after, access) = await restarted(info.id, of: session)

        let back = try await world.permissions.withSavesHeld {
            let back = Task { try await after.open(hello(made.secret, era: .legacy, resuming: info.id)) }
            try await world.permissions.untilASaveWaits()
            let before = try await after.helperHello(RemoteHelperHello(fingerprint: nil))
            await after.keep(info.id, clientKey: session.client.key)
            let found = try await after.helperHello(RemoteHelperHello(fingerprint: nil))
            #expect(found.open == [info.id] && found.sequence == before.sequence, "nothing added")
            return back
        }
        let (resumed, _, _) = try await back.value

        #expect(resumed.id == session.id)
        #expect(try await after.remoteConnections().map(\.attached) == [true])
        #expect(try await after.remoteStatus().connections == 1)
        _ = try await after.changeRemoteSettings(RemoteSettingsChange(local: false))
        #expect(ended.value == [session.id])
        #expect(try await after.remoteConnections().isEmpty)
        #expect(await access.session(session.id) == nil)
        #expect(try await world.supervisor.info(of: "dev").control == nil)
    }

    @Test func aRecoveredHoldersWaitDoesNotEndItOnceAHelloHasItBack() async throws {
        let clock = ManualClock()
        let (made, session, info) = try await aHolder()
        let (after, access) = await restarted(info.id, of: session, clock: clock)

        let back = try await world.permissions.withSavesHeld {
            let back = Task { try await after.open(hello(made.secret, era: .legacy, resuming: info.id)) }
            try await world.permissions.untilASaveWaits()
            await after.keep(info.id, clientKey: session.client.key)
            return back
        }
        _ = try await back.value

        #expect(clock.sleepers == 0, "an attached session waits for no helper")
        clock.advance(by: .seconds(120))
        #expect(await access.session(session.id) != nil)
        #expect(try await world.supervisor.info(of: "dev").control?.holder.session == session.id)
        #expect(try await after.remoteConnections().map(\.attached) == [true])
        #expect(try await after.helperHello(RemoteHelperHello(fingerprint: nil)).open == [info.id])
    }

    @Test func aRevocationWhileAHelloTakesAHolderBackEndsItOnce() async throws {
        let (made, session, info) = try await aHolder()
        let (after, access) = await restarted(info.id, of: session)

        let back = try await world.permissions.withSavesHeld {
            let back = Task { try await after.open(hello(made.secret, era: .legacy, resuming: info.id)) }
            try await world.permissions.untilASaveWaits()
            #expect(
                try await after.helperHello(RemoteHelperHello(fingerprint: nil)).open == [info.id],
                "the helper keeps it meanwhile")
            try await after.revokeRemoteToken("ci")
            #expect(try await after.helperHello(RemoteHelperHello(fingerprint: nil)).open.isEmpty)
            await after.keep(info.id, clientKey: session.client.key)
            return back
        }
        await #expect(throws: ServiceError.remoteTokenRefused) { try await back.value }

        #expect(ended.value == [session.id])
        #expect(try await after.remoteConnections().isEmpty)
        #expect(try await after.helperHello(RemoteHelperHello(fingerprint: nil)).open.isEmpty)
        #expect(await access.session(session.id) == nil)
        #expect(try await world.supervisor.info(of: "dev").control == nil)
    }

    @Test func aHolderTakenBackEndsOnceWhateverEndsIt() async throws {
        let (made, session, info) = try await aHolder()
        let (after, access) = await restarted(info.id, of: session)

        let back = try await world.permissions.withSavesHeld {
            let back = Task { try await after.open(hello(made.secret, era: .legacy, resuming: info.id)) }
            try await world.permissions.untilASaveWaits()
            await after.keep(info.id, clientKey: session.client.key)
            return back
        }
        _ = try await back.value

        try await after.endRemoteSession(info.id)
        #expect(try await after.remoteConnections().isEmpty)
        #expect(try await after.helperHello(RemoteHelperHello(fingerprint: nil)).open.isEmpty)
        #expect(await access.session(session.id) == nil)
        #expect(try await world.supervisor.info(of: "dev").control == nil)
        try await after.endRemoteSession(info.id)
        try await after.revokeRemoteToken("ci")
        #expect(ended.value == [session.id])
    }

    @Test func aHandOverWhileAHelloTakesAHolderBackReachesTheNextHelper() async throws {
        let (made, session, info) = try await aHolder()
        let (after, access) = await restarted(info.id, of: session)

        let handoff = Data(#"{"answered":[],"lines":[],"unread":""}"#.utf8)
        let back = try await world.permissions.withSavesHeld {
            let back = Task { try await after.open(hello(made.secret, era: .legacy, resuming: info.id)) }
            try await world.permissions.untilASaveWaits()
            try await after.handOff([
                RemoteDetachedSession(
                    id: info.id, credential: .token(made.token.id), era: .legacy, address: "127.0.0.1:52200",
                    mcpSession: "abc",
                    handoff: handoff)
            ])
            return back
        }
        let (_, _, attachment) = try await back.value
        await after.attachmentEnded(attachment)

        let state = try await after.helperHello(RemoteHelperHello(fingerprint: nil))
        #expect(state.open == [info.id])
        #expect(state.detached.map(\.mcpSession) == ["abc"] && state.detached.first?.handoff == handoff)
        let (resumed, _, _) = try await after.open(hello(made.secret, era: .legacy, resuming: info.id))
        #expect(resumed.id == session.id && resumed.remote?.address == "127.0.0.1:52144", "the hello's origin")
        #expect(await access.session(session.id) != nil)
        #expect(try await world.supervisor.info(of: "dev").control?.holder.session == session.id)
    }

    @Test func aHandOverWhileAHelloTakesAHolderBackEndsWithThatOpen() async throws {
        let (made, session, info) = try await aHolder()
        let (after, _) = await restarted(info.id, of: session)

        let back = try await world.permissions.withSavesHeld {
            let back = Task { try await after.open(hello(made.secret, era: .legacy, resuming: info.id)) }
            try await world.permissions.untilASaveWaits()
            try await after.handOff([
                RemoteDetachedSession(
                    id: info.id, credential: .token(made.token.id), era: .legacy, address: "127.0.0.1:52200",
                    mcpSession: "abc",
                    handoff: Data("{}".utf8))
            ])
            _ = try await after.changeRemoteSettings(RemoteSettingsChange(local: false))
            return back
        }
        await #expect(throws: ServiceError.remoteUnavailable("Local is off on this Mac")) { try await back.value }
        #expect(ended.value == [session.id])
        #expect(try await world.supervisor.info(of: "dev").control == nil)

        _ = try await after.changeRemoteSettings(RemoteSettingsChange(local: true))
        await after.keep(info.id, clientKey: session.client.key)
        let (_, _, attachment) = try await after.open(hello(made.secret, era: .legacy, resuming: info.id))
        await after.attachmentEnded(attachment)
        let state = try await after.helperHello(RemoteHelperHello(fingerprint: nil))
        #expect(state.detached.map(\.id) == [info.id], "a later session of the id")
        #expect(state.detached.first?.mcpSession == nil && state.detached.first?.handoff == nil)
    }

    // A 2026-07-28 client's session of token ci that holds dev's lease, and the osmatesd after a restart that keeps it.
    func aModernHolder(clock: any Clock<Duration> = ContinuousClock()) async throws -> (
        RemoteTokenCreated, AgentSession, RemoteAgentSession, RemoteSessions, AgentAccess
    ) {
        let before = remote()
        let machine = try await world.machine()
        try await world.run(machine)
        let made = try await before.createRemoteToken(RemoteTokenRequest(name: "ci"))
        let (session, info, _) = try await before.open(hello(made.secret))
        _ = try await world.supervisor.takeControl(of: machine.id, for: LeaseHolder(session), takingSnapshot: false)
        let (after, access) = await restarted(info.id, of: session, clock: clock)
        return (made, session, info, after, access)
    }

    func handOver(_ info: RemoteAgentSession, to after: RemoteSessions) -> Task<Void, any Error> {
        Task {
            try await after.handOff([
                RemoteDetachedSession(
                    id: info.id, credential: info.credential, era: .modern, address: "127.0.0.1:52200")
            ])
        }
    }

    @Test func aModernHelloWhileAHandOverOpensItsTokensSessionTakesThatSession() async throws {
        let clock = ManualClock()
        let (made, session, info, after, access) = try await aModernHolder(clock: clock)

        let (handing, back) = try await world.permissions.withSavesHeld {
            let handing = handOver(info, to: after)
            try await world.permissions.untilASaveWaits()
            let back = Task { try await after.open(hello(made.secret)) }
            try await eventually(timeout: .seconds(10)) { await after.hellosWaiting == 1 }
            return (handing, back)
        }
        try await handing.value
        let (resumed, resumedInfo, _) = try await back.value

        #expect(resumed.id == session.id && resumedInfo.id == info.id)
        #expect(try await after.remoteConnections().map(\.attached) == [true])
        #expect(try await after.helperHello(RemoteHelperHello(fingerprint: nil)).open == [info.id])
        #expect(clock.sleepers == 0, "an attached session waits for no helper")
        clock.advance(by: .seconds(120))
        #expect(await access.session(session.id) != nil)
        #expect(try await world.supervisor.info(of: "dev").control?.holder.session == session.id)
        #expect(ended.value.isEmpty)
    }

    @Test func aModernHelloOpensItsOwnSessionWhenTheHandOverItWaitedForEnds() async throws {
        let (made, session, info, after, _) = try await aModernHolder()

        let (handing, back) = try await world.permissions.withSavesHeld {
            let handing = handOver(info, to: after)
            try await world.permissions.untilASaveWaits()
            let back = Task { try await after.open(hello(made.secret)) }
            try await eventually(timeout: .seconds(10)) { await after.hellosWaiting == 1 }
            try await after.endRemoteSession(info.id)
            return (handing, back)
        }
        try await handing.value
        let (own, ownInfo, _) = try await back.value

        #expect(own.id != session.id && ownInfo.credential == .token(made.token.id) && ownInfo.era == .modern)
        #expect(ended.value == [session.id])
        #expect(try await world.supervisor.info(of: "dev").control == nil)
        #expect(try await after.helperHello(RemoteHelperHello(fingerprint: nil)).open == [ownInfo.id])
        #expect(try await after.remoteConnections().count == 1)
    }
}
