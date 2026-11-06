import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// Permissions in the Agents window and a machine's pane: grants by client and target, the creator's access, one
// editor and one request (ADR-0107 points 3 to 6).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct PermissionsModelTests {
    static let claude = AgentClient(
        key: "identifier \"com.anthropic.claude-code\"", kind: .team, name: "claude-code",
        organization: "Anthropic PBC", signer: "Developer ID Application: Anthropic PBC (Q6L2SF6YDW)",
        executable: "/Users/dat/.local/bin/claude")
    static let helper = AgentClient(key: "cdhash:ab12", kind: .adHoc, name: "helper", executable: "/tmp/helper")
    static let dev = VirtualMachineID()
    static let other = VirtualMachineID()
    static let made = VirtualMachineID()
    static let now = Date(timeIntervalSince1970: 2_000_000_000)

    static func grant(
        _ client: AgentClient, _ target: PermissionTarget, _ scopes: Set<AgentScope>, expires: Date? = nil,
        session: AgentSessionID? = nil, needsConfirmation: Bool = false
    ) -> PermissionGrant {
        PermissionGrant(
            clientKey: client.key, target: target, scopes: scopes, grantedAt: now, expiresAt: expires,
            session: session, needsConfirmation: needsConfirmation)
    }

    static let permissions = AgentPermissions(
        clients: [
            KnownClient(client: claude, firstSeen: now, lastSeen: now),
            KnownClient(client: helper, firstSeen: now, lastSeen: now),
        ],
        grants: [
            grant(claude, .machine(dev), [.observe]),
            grant(claude, .machine(dev), [.input], expires: now.addingTimeInterval(3600)),
            grant(claude, .newMachines, [.lifecycle]),
            grant(
                helper, .machine(other), [.observe],
                session: .process(MachineOwner(processIdentifier: 9, startedAt: now))),
        ],
        machineNames: [dev: "dev", other: "other", made: "made"],
        creatorAccess: [
            CreatorAccess(
                machine: made, client: claude.key,
                scopes: Set(AgentScope.allCases).subtracting([.hostTransfer, .network]))
        ])

    let access = FakeAgentAccess(PermissionsModelTests.permissions)

    func model() async -> PermissionsModel {
        let now = Self.now
        let model = PermissionsModel(access: access, now: { now })
        await model.load()
        return model
    }

    @Test func groupsGrantsByClientAndTarget() async throws {
        let model = await model()
        let claude = try #require(model.groups.first { $0.known.client == Self.claude })
        #expect(claude.targets.map(\.target) == [.machine(Self.dev), .newMachines])
        let dev = try #require(claude.targets.first)
        #expect(dev.scopes == [.observe, .input] && dev.duration == .always)
        #expect(dev.until == Self.now.addingTimeInterval(3600))
        #expect(model.groups.map(\.known.client.key) == [Self.claude.key, Self.helper.key])
    }

    // The library's search field over Permissions (ADR-0155).
    @Test func theSearchFindsAgentsByNameDeveloperOrMachine() async {
        let model = await model()

        #expect(model.groups(matching: " ").map(\.known.client.key) == [Self.claude.key, Self.helper.key])
        let anthropic = model.groups(matching: "anthropic")
        #expect(anthropic.map(\.targets.count) == [2] && anthropic.first?.created.count == 1, "every row of the agent")
        #expect(model.groups(matching: "OTHER").map(\.known.client.key) == [Self.helper.key])
        let dev = model.groups(matching: "claude dev")
        #expect(dev.first?.targets.map(\.target) == [.machine(Self.dev)] && dev.first?.created.isEmpty == true)
        let made = model.groups(matching: "made")
        #expect(made.first?.targets.isEmpty == true && made.first?.created.map(\.machine) == [Self.made])
        #expect(model.groups(matching: "helper dev").isEmpty)
        #expect(model.groups(matching: "zzz").isEmpty)
    }

    @Test func theSearchFindsQuestionsByAgentOrMachine() async {
        let session = AgentSessionID.process(MachineOwner(processIdentifier: 9, startedAt: Self.now))
        let copy = ApprovalRequest(
            sequence: 1, client: Self.helper, session: session,
            subject: .copy(
                CopyQuestion(
                    direction: .toGuest, machine: Self.other, machineName: "other", guestPath: "/tmp/a",
                    hostPath: "/Users/dat/a")), createdAt: Self.now)
        let create = ApprovalRequest(
            sequence: 2, client: Self.claude, session: session,
            subject: .grant(GrantQuestion(target: .newMachines, machineName: nil, needed: [.lifecycle], offered: [])),
            createdAt: Self.now)
        access.permissionsShown.questions = [copy, create]
        let model = await model()

        #expect(model.questions(matching: "").map(\.id) == [copy.id, create.id])
        #expect(model.questions(matching: "other").map(\.id) == [copy.id])
        #expect(model.questions(matching: "Anthropic").map(\.id) == [create.id])
        #expect(model.questions(matching: "helper dev").isEmpty)
    }

    @Test func showsCreatorAccessReadOnly() async throws {
        let model = await model()
        let made = try #require(model.creator(of: Self.made))
        #expect(made.client == Self.claude.key && !made.scopes.contains(.hostTransfer))
        #expect(model.groups.first?.created == [made])
        #expect(model.rows(on: Self.made).isEmpty, "a creator's access has no grant to edit or revoke")
    }

    @Test func listsTheAgentsThatMayUseAMachine() async {
        let model = await model()
        #expect(model.rows(on: Self.dev).map(\.client) == [Self.claude.key])
        #expect(model.rows(on: Self.other).map(\.client) == [Self.helper.key])
    }

    @Test func theEditorStartsFromTheUnionOfTheClientsGrants() async {
        let model = await model()
        let editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        #expect(editor.values.scopes == [.observe, .input] && editor.values.duration == .always)
        #expect(!editor.isNew && !editor.sessionOnly)
    }

    @Test func saveIsOffUntilSomethingChanges() async {
        let model = await model()
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        #expect(!editor.canSave)
        editor.set(.execUser, true)
        #expect(editor.canSave)
        editor.set(.execUser, false)
        #expect(!editor.canSave)
        #expect(!model.editor().canSave, "a new grant needs a client, a target and a scope")
    }

    @Test func savingSendsOneReplacingGrant() async {
        let model = await model()
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        editor.set(.observe, false)
        editor.set(.execUser, true)
        #expect(await model.save(editor))
        #expect(
            access.grants == [
                GrantRequest(
                    client: Self.claude.key, target: .machine(Self.dev.description), scopes: [.input, .execUser],
                    duration: .always, replacing: true)
            ])
        #expect(access.revokes.isEmpty)
    }

    @Test func untickingEverythingRevokes() async {
        let model = await model()
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        editor.set(.observe, false)
        editor.set(.input, false)
        #expect(editor.revokes && editor.canSave)
        #expect(await model.save(editor))
        #expect(access.revokes == [RevokeRequest(client: Self.claude.key, target: .machine(Self.dev.description))])
        #expect(access.grants.isEmpty)
    }

    @Test func aSessionOnlyClientSaysSaveKeepsIt() async {
        let model = await model()
        let editor = model.editor(for: Self.helper, target: .machine(Self.other))
        #expect(editor.sessionOnly && editor.canSave)
        #expect(editor.values.duration == .day)
        #expect(await model.save(editor))
        #expect(access.grants.first?.duration == .day && access.grants.first?.replacing == true)
    }

    @Test func newMachinesTakeOnlyLifecycle() async {
        let model = await model()
        var editor = model.editor(for: Self.claude)
        editor.set(.observe, true)
        editor.target = .newMachines
        #expect(editor.values.scopes.isSubset(of: [.lifecycle]) && editor.offeredScopes == [.lifecycle])
        editor.set(.input, true)
        #expect(!editor.values.scopes.contains(.input))
        let fresh = GrantEditor(client: .known(Self.claude), target: .newMachines)
        #expect(fresh.values.scopes == [.lifecycle])
    }

    @Test func durationsFollowTheSignature() async {
        let model = await model()
        #expect(model.editor(for: Self.claude).durations == [.day, .always])
        var editor = model.editor(for: Self.helper)
        #expect(editor.durations == [.day] && editor.values.duration == .day)
        editor.client = .known(Self.claude)
        #expect(editor.durations == [.day, .always])
        editor.values.duration = .always
        editor.client = .known(Self.helper)
        #expect(editor.values.duration == .day)
    }

    // The Permissions inspector's pop-up: unset reads as full, and a change goes to osmatesd (ADR-0143).
    @Test func setsTheClientsProfile() async {
        let model = await model()
        #expect(model.profile(of: Self.claude.key) == nil)

        await model.setProfile(.readOnly, of: Self.claude.key)

        #expect(access.profiles == [ClientProfileRequest(client: Self.claude.key, profile: .readOnly)])
        #expect(model.profile(of: Self.claude.key) == .readOnly && model.failure == nil)
        access.fail(.invalidInput("no"))
        await model.setProfile(.operator, of: Self.claude.key)
        #expect(model.failure?.action == .profile && model.profile(of: Self.claude.key) == .readOnly)
    }

    @Test func revokeSendsTheClientAndTarget() async {
        let model = await model()
        await model.revoke(client: Self.claude.key, target: .newMachines)
        #expect(access.revokes == [RevokeRequest(client: Self.claude.key, target: .newMachines)])
    }

    @Test func revokeAllSendsEverything() async {
        let model = await model()
        await model.revokeAll(client: Self.helper.key)
        #expect(access.revokes == [RevokeRequest(client: Self.helper.key, target: .everything)])
    }

    // osmatesd alone knows a program by its signature, so its grants there are added to.
    @Test func aClientByItsProgramPath() async {
        let model = await model()
        var editor = model.editor(target: .machine(Self.dev))
        editor.client = .program("/Applications/Agent.app/Contents/MacOS/agent")
        editor = model.loaded(editor)
        editor.set(.observe, true)
        #expect(editor.durations == [.day, .always])
        #expect(await model.save(editor))
        #expect(access.grants.first?.client == "/Applications/Agent.app/Contents/MacOS/agent")
        #expect(access.grants.first?.replacing == false)
    }

    // Allow an Agent… on a machine where the picked client has grants edits them, so Save keeps what stays ticked.
    @Test func pickingAClientStartsFromWhatItHasThere() async {
        let model = await model()
        var editor = model.editor(target: .machine(Self.dev))
        #expect(editor.picksClient && editor.isNew)
        editor.client = .known(Self.claude)
        editor = model.loaded(editor)
        #expect(!editor.isNew && editor.values.scopes == [.observe, .input] && !editor.canSave)
        editor.set(.execUser, true)
        #expect(await model.save(editor))
        #expect(
            access.grants == [
                GrantRequest(
                    client: Self.claude.key, target: .machine(Self.dev.description),
                    scopes: [.observe, .input, .execUser], duration: .always, replacing: true)
            ])
    }

    @Test func pickingAMachineStartsFromWhatTheClientHasThere() async {
        let model = await model()
        var editor = model.editor(for: Self.claude)
        editor.set(.snapshots, true)
        editor.target = .machine(Self.other)
        editor = model.loaded(editor)
        #expect(editor.isNew && editor.values.scopes == [.snapshots], "what was ticked for a new machine stays")
        editor.target = .machine(Self.dev)
        editor = model.loaded(editor)
        #expect(!editor.isNew && editor.values.scopes == [.observe, .input])
        editor.target = .machine(Self.other)
        editor = model.loaded(editor)
        #expect(editor.isNew && editor.values.scopes.isEmpty, "another client's grants do not stay ticked")
        editor.set(.observe, true)
        #expect(await model.save(editor))
        #expect(
            access.grants.first?.replacing == false && access.grants.first?.target == .machine(Self.other.description))
    }

    @Test func grantsOf24HoursStartAt24Hours() async {
        access.permissionsShown.grants = [
            Self.grant(Self.claude, .machine(Self.dev), [.observe], expires: Self.now.addingTimeInterval(3600)),
            Self.grant(Self.claude, .machine(Self.dev), [], needsConfirmation: true),
        ]
        let model = await model()
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        #expect(editor.values.duration == .day, "End Session's marker counts for no duration")
        #expect(model.groups.first?.targets.first?.duration == .day)
        editor.set(.input, true)
        #expect(await model.save(editor))
        #expect(access.grants.first?.duration == .day)
    }

    @Test func anExpiredGrantGivesNothingAndShowsNowhere() async {
        access.permissionsShown.grants = [
            Self.grant(Self.claude, .machine(Self.dev), [.observe]),
            Self.grant(Self.claude, .machine(Self.dev), [.execAdmin], expires: Self.now.addingTimeInterval(-60)),
            Self.grant(Self.claude, .machine(Self.other), [.input], expires: Self.now.addingTimeInterval(-60)),
        ]
        let model = await model()
        let claude = model.groups.first { $0.known.client == Self.claude }
        #expect(claude?.targets.map(\.target) == [.machine(Self.dev)])
        #expect(claude?.targets.first?.scopes == [.observe] && claude?.targets.first?.until == nil)
        #expect(model.editor(for: Self.claude, target: .machine(Self.dev)).values.scopes == [.observe])
        #expect(model.editor(for: Self.claude, target: .machine(Self.other)).isNew)
    }

    @Test func aFailureBecomesARecoverableFailure() async throws {
        let model = await model()
        access.fail(.invalidInput("OSMates has not seen a client called helper."))
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        editor.set(.snapshots, true)
        #expect(!(await model.save(editor)))
        let failure = try #require(model.failure)
        #expect(failure.action == .save)
        let recoverable = RecoverableFailure(title: "t", error: failure.error, performing: [])
        #expect(recoverable.recoverySuggestion?.contains("has not seen a client") == true)
        await model.revoke(client: Self.claude.key, target: .newMachines)
        #expect(model.failure?.action == .revoke)
    }
}
