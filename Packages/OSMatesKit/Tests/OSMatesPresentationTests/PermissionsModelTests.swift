import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Observation
import Testing

// Permissions in the library and a machine's pane: grants by client and target, the creator's access, one editor that
// sends only what changed, live reads and the failures they show (ADR-0107 points 3 to 6, ADR-0155 point 11).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct PermissionsModelTests {
    static let claude = AgentClient(
        key: "identifier \"com.anthropic.claude-code\"", kind: .team, name: "claude-code",
        organization: "Anthropic PBC", signer: "Developer ID Application: Anthropic PBC (Q6L2SF6YDW)",
        executable: "/Users/alex/.local/bin/claude")
    static let helper = AgentClient(key: "cdhash:ab12", kind: .adHoc, name: "helper", executable: "/tmp/helper")
    static let unidentified = AgentClient(key: "session:7", kind: .unidentified, name: "node")
    static let guest = AgentClient.guest(of: dev, named: "dev")
    static let dev = VirtualMachineID()
    static let other = VirtualMachineID()
    static let made = VirtualMachineID()
    static let clone = VirtualMachineID()
    static let now = Date(timeIntervalSince1970: 2_000_000_000)

    static func grant(
        _ client: AgentClient, _ target: PermissionTarget, _ scopes: Set<AgentScope>, expires: Date? = nil,
        session: AgentSessionID? = nil, needsConfirmation: Bool = false, folders: [FolderAllowance] = []
    ) -> PermissionGrant {
        PermissionGrant(
            clientKey: client.key, target: target, scopes: scopes, folders: folders, grantedAt: now,
            expiresAt: expires, session: session, needsConfirmation: needsConfirmation)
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
        machineNames: [dev: "dev", other: "other", made: "made", clone: "made-2"],
        creatorAccess: [
            CreatorAccess(
                machine: made, client: claude.key,
                scopes: Set(AgentScope.allCases).subtracting([.hostTransfer, .network])),
            CreatorAccess(machine: clone, client: claude.key, scopes: [.observe, .input], origin: dev),
        ])

    let access = FakeAgentAccess(PermissionsModelTests.permissions)

    func model() async -> PermissionsModel {
        let now = Self.now
        let model = PermissionsModel(access: access, now: { now })
        await model.load()
        return model
    }

    func save(_ editor: inout GrantEditor, in model: PermissionsModel) async -> Bool {
        await model.save(&editor)
    }

    @Test func groupsGrantsByClientAndTarget() async throws {
        let model = await model()
        let claude = try #require(model.groups.first { $0.known.client == Self.claude })
        #expect(claude.targets.map(\.target) == [.machine(Self.dev), .newMachines])
        let dev = try #require(claude.targets.first)
        #expect(dev.scopes == [.observe, .input] && dev.duration == .always)
        #expect(dev.until == Self.now.addingTimeInterval(3600))
        #expect(dev.lasting == [.observe: .always, .input: .until(Self.now.addingTimeInterval(3600))] && dev.isMixed)
        #expect(model.groups.map(\.known.client.key) == [Self.claude.key, Self.helper.key])
    }

    // The library's search field over Permissions (ADR-0155).
    @Test func theSearchFindsAgentsByNameDeveloperOrMachine() async {
        let model = await model()

        #expect(model.groups(matching: " ").map(\.known.client.key) == [Self.claude.key, Self.helper.key])
        let anthropic = model.groups(matching: "anthropic")
        #expect(anthropic.map(\.targets.count) == [2] && anthropic.first?.created.count == 2, "every row of the agent")
        #expect(model.groups(matching: "OTHER").map(\.known.client.key) == [Self.helper.key])
        let dev = model.groups(matching: "claude dev")
        #expect(dev.first?.targets.map(\.target) == [.machine(Self.dev)] && dev.first?.created.isEmpty == true)
        let made = model.groups(matching: "made-2")
        #expect(made.first?.targets.isEmpty == true && made.first?.created.map(\.machine) == [Self.clone])
        #expect(model.groups(matching: "helper dev").isEmpty)
        #expect(model.groups(matching: "zzz").isEmpty)
    }

    static func waiting() -> (copy: WaitingQuestion, create: WaitingQuestion, paired: WaitingQuestion) {
        let session = AgentSessionID.process(MachineOwner(processIdentifier: 9, startedAt: now))
        let copy = ApprovalRequest(
            sequence: 1, client: helper, session: session,
            subject: .copy(
                CopyQuestion(
                    direction: .toGuest, machine: other, machineName: "other", guestPath: "/tmp/a",
                    hostPath: "/Users/alex/a")), createdAt: now)
        let create = ApprovalRequest(
            sequence: 2, client: claude, session: session,
            subject: .grant(GrantQuestion(target: .newMachines, machineName: nil, needed: [.lifecycle], offered: [])),
            createdAt: now)
        let paired = ApprovalRequest(
            sequence: 3, client: claude, session: session, subject: .useAgain(machine: other, name: "windows"),
            createdAt: now)
        return (
            WaitingQuestion(copy), WaitingQuestion(create),
            WaitingQuestion(paired, mac: RemoteDeviceID(), macName: "Mac mini")
        )
    }

    @Test func theSearchFindsQuestionsByAgentMachineOrMac() async {
        let (copy, create, paired) = Self.waiting()
        let questions = [copy, create, paired]
        let model = await model()

        #expect(model.waiting(questions, matching: "").map(\.id) == [copy.id, create.id, paired.id])
        #expect(model.waiting(questions, matching: "other").map(\.id) == [copy.id])
        #expect(model.waiting(questions, matching: "Anthropic").map(\.id) == [create.id, paired.id])
        #expect(model.waiting(questions, matching: "mini").map(\.id) == [paired.id])
        #expect(model.waiting(questions, matching: "helper dev").isEmpty)
    }

    // Show Permissions for This Machine, and the toolbar's Machine picker: that machine's rows and questions alone, a
    // paired Mac's machines being none of this Mac's.
    @Test func theMachinePickerKeepsOneMachinesRowsAndQuestions() async {
        let (copy, create, paired) = Self.waiting()
        let model = await model()
        model.machine = Self.other

        #expect(model.groups(matching: "").map(\.known.client.key) == [Self.helper.key])
        #expect(model.groups(matching: "").first?.targets.map(\.target) == [.machine(Self.other)])
        #expect(model.waiting([copy, create, paired], matching: "").map(\.id) == [copy.id])
        model.machine = Self.made
        #expect(model.groups(matching: "").first?.created.map(\.machine) == [Self.made])
        #expect(model.groups(matching: "").first?.targets.isEmpty == true)
    }

    @Test func thePickerListsTheLibraryThenTheOtherMachinesOsmatesdNames() async {
        let model = await model()
        let filter = model.machineFilter(library: [(id: Self.dev, name: "dev")], temporary: [Self.clone])
        let names = filter.choices.compactMap { choice -> String? in
            if case .machine(let machine) = choice { machine.name } else { nil }
        }
        #expect(filter.choices.first == .all)
        #expect(names == ["dev", "made", "made-2", "other"])
        #expect(filter.choice(for: Self.clone).id == Self.clone)
    }

    // A creator row's link selects the agent's row where its access comes from, and clears what hides it.
    @Test func aCreatorRowShowsWhereItsAccessComesFrom() async throws {
        let model = await model()
        let clone = try #require(model.creator(of: Self.clone))
        var search = "made-2"
        model.machine = Self.clone

        #expect(
            model.reveal(sourceOf: clone, search: &search)
                == .grant(client: Self.claude.key, target: .machine(Self.dev)))
        #expect(model.machine == nil && search.isEmpty)

        var kept = "claude"
        let original = try #require(model.creator(of: Self.made))
        #expect(
            model.reveal(sourceOf: original, search: &kept) == .grant(client: Self.claude.key, target: .newMachines))
        #expect(kept == "claude", "a search that shows the row stays")
    }

    // With no grant left where a made machine's access comes from, its link selects a row there that allows nothing and
    // offers Allow…. A machine's Settings lists grants only.
    @Test func aSourceWithNoGrantLeftStillHasARow() async throws {
        let model = await model()
        await model.revoke(client: Self.claude.key, target: .newMachines)
        await model.revoke(client: Self.claude.key, target: .machine(Self.dev))
        let original = try #require(model.creator(of: Self.made))
        let clone = try #require(model.creator(of: Self.clone))
        var search = ""

        for (made, target) in [(original, PermissionTarget.newMachines), (clone, .machine(Self.dev))] {
            let selection = model.reveal(sourceOf: made, search: &search)
            #expect(selection == .grant(client: Self.claude.key, target: target))
            let row = try #require(model.row(selection))
            #expect(row.scopes.isEmpty && !row.hasGrants)
            #expect(model.editor(for: Self.claude, target: target).isNew, "its editor allows")
        }
        let targets = model.groups.first { $0.id == Self.claude.key }?.targets
        #expect(targets?.map(\.target) == [.newMachines, .machine(Self.dev)])
        #expect(model.rows(on: Self.dev).isEmpty)
    }

    @Test func anExpiredNewMachinesGrantLeavesItsSourceRow() async throws {
        access.permissionsShown.grants = [
            Self.grant(Self.claude, .newMachines, [.lifecycle], expires: Self.now.addingTimeInterval(-1))
        ]
        let model = await model()
        let original = try #require(model.creator(of: Self.made))
        var search = "made"
        let selection = model.reveal(sourceOf: original, search: &search)
        #expect(selection == .grant(client: Self.claude.key, target: .newMachines) && search.isEmpty)
        #expect(model.row(selection)?.hasGrants == false)
    }

    // A clone of a clone the agent made, with no grant on the first, shows that one's creator row; a clone of a machine
    // that is gone has no source and no row for it.
    @Test func aSourceIsTheOriginsCreatorRowOrNothingOnceItIsGone() async throws {
        let second = VirtualMachineID()
        let orphan = VirtualMachineID()
        access.permissionsShown.creatorAccess += [
            CreatorAccess(machine: second, client: Self.claude.key, scopes: [], origin: Self.made),
            CreatorAccess(machine: orphan, client: Self.claude.key, scopes: [], origin: VirtualMachineID()),
        ]
        access.permissionsShown.machineNames[second] = "made-3"
        access.permissionsShown.machineNames[orphan] = "orphan"
        let model = await model()
        var search = ""

        let cloned = try #require(model.creator(of: second))
        #expect(model.reveal(sourceOf: cloned, search: &search) == .creator(Self.made))
        let gone = try #require(model.creator(of: orphan))
        #expect(model.selection(sourceOf: gone) == nil)
        search = "orphan"
        #expect(model.reveal(sourceOf: gone, search: &search) == nil && search == "orphan")
        let targets = model.groups.first { $0.id == Self.claude.key }?.targets.map(\.target)
        #expect(targets == [.machine(Self.dev), .newMachines], "no row for the gone origin or the made one")
    }

    // The same program may run on both Macs under one key; this Mac's Access Limit and dates are not that Mac's.
    @Test func aPairedMacsQuestionKnowsNothingOfThisMacsAgent() async {
        let (_, create, paired) = Self.waiting()
        access.permissionsShown.clients[0].profile = .operator
        let model = await model()
        #expect(paired.question.client.key == Self.claude.key)
        #expect(model.known(of: .question(create.id), among: [create, paired])?.profile == .operator)
        #expect(model.known(of: .question(paired.id), among: [create, paired]) == nil)
        #expect(model.agent(of: .question(paired.id), among: [create, paired]) == Self.claude)
        #expect(model.known(of: .grant(client: Self.claude.key, target: .newMachines), among: [])?.profile == .operator)
    }

    @Test func eachRowNamesItsAgent() async {
        let (copy, _, _) = Self.waiting()
        let model = await model()
        #expect(model.agent(of: .grant(client: Self.claude.key, target: .newMachines), among: []) == Self.claude)
        #expect(model.agent(of: .creator(Self.made), among: []) == Self.claude)
        #expect(model.agent(of: .question(copy.id), among: [copy]) == Self.helper)
        #expect(model.agent(of: .agent(Self.helper.key), among: []) == Self.helper)
        #expect(model.agent(of: nil, among: []) == nil)
    }

    @Test func showsCreatorAccessReadOnly() async throws {
        let model = await model()
        let made = try #require(model.creator(of: Self.made))
        #expect(made.client == Self.claude.key && !made.scopes.contains(.hostTransfer))
        #expect(model.groups.first?.created.first == made)
        #expect(model.rows(on: Self.made).isEmpty, "a creator's access has no grant to edit or revoke")
    }

    @Test func listsTheAgentsThatMayUseAMachine() async {
        let model = await model()
        #expect(model.rows(on: Self.dev).map(\.client) == [Self.claude.key])
        #expect(model.rows(on: Self.other).map(\.client) == [Self.helper.key])
    }

    // The Access Limit shows on the client and on each of its rows, only below Full (ADR-0143).
    @Test func theAccessLimitShowsBelowFull() async {
        access.permissionsShown.clients[0].profile = .operator
        access.permissionsShown.clients[1].profile = .full
        let model = await model()

        #expect(model.profile(of: Self.claude.key) == .operator && model.limit(of: Self.claude.key) == .operator)
        #expect(model.groups.first?.targets.allSatisfy { $0.limit == .operator } == true)
        #expect(model.limit(of: Self.helper.key) == nil && model.groups.last?.targets.first?.limit == nil)
        #expect(access.profiles.isEmpty, "reading it changes nothing")
    }

    // The inspector's picker sends the limit by the client's key, and the list takes osmatesd's answer; the limit it
    // has already sends nothing.
    @Test func theInspectorChangesTheAccessLimit() async {
        let model = await model()

        await model.setProfile(.readOnly, of: Self.claude.key)

        #expect(access.profiles == [ClientProfileRequest(client: Self.claude.key, profile: .readOnly)])
        #expect(model.limit(of: Self.claude.key) == .readOnly)
        #expect(model.groups.first?.targets.allSatisfy { $0.limit == .readOnly } == true)
        await model.setProfile(.readOnly, of: Self.claude.key)
        await model.setProfile(.full, of: Self.helper.key)
        #expect(access.profiles.count == 1, "nothing to change")
        await model.setProfile(.operator, of: "identifier \"com.example.unknown\"")
        #expect(access.profiles.count == 1, "an agent this Mac does not know")
    }

    // A limit osmatesd refuses is the window's alert, and the picker shows what osmatesd has.
    @Test func aRefusedAccessLimitIsTheWindowsFailure() async throws {
        let model = await model()
        access.fail(.invalidInput("node is known by its session only, which ends with it, so it keeps no profile."))

        await model.setProfile(.operator, of: Self.claude.key)

        let failure = try #require(model.failure)
        #expect(failure.action == .profile && model.profile(of: Self.claude.key) == nil)
        let recoverable = RecoverableFailure(title: "t", error: failure.error, performing: [])
        #expect(recoverable.recoverySuggestion?.contains("keeps no profile") == true)
    }

    // Choose Program… names a program that has not asked yet by its executable's path, which osmatesd reads the
    // signature of when Save grants; it has nothing to start from, and picking an agent instead forgets it.
    @Test func aChosenProgramIsAllowedByItsPath() async {
        let path = "/Applications/Agent.app/Contents/MacOS/Agent"
        let model = await model()
        var editor = model.editor(target: .machine(Self.dev))
        editor.agent = .known(Self.claude)
        editor.program = path
        #expect(editor.client == nil && editor.agent == .program(path) && editor.reference == path)
        editor = model.loaded(editor)
        #expect(editor.isNew && editor.values.scopes.isEmpty && editor.durations == [.day, .always])
        #expect(!editor.canSave)
        editor.set(.observe, true)

        #expect(await save(&editor, in: model))

        #expect(
            access.grants == [
                GrantRequest(
                    client: path, target: .machine(Self.dev.description), scopes: [.observe], duration: .day,
                    replacing: false)
            ])
        editor.agent = .known(Self.helper)
        #expect(editor.program == nil && editor.reference == Self.helper.key && editor.durations == [.day])
        editor.agent = nil
        #expect(editor.reference == nil && !editor.canSave)
    }

    // A program osmatesd cannot read as one says why in the sheet.
    @Test func aProgramOsmatesdCannotReadStaysInTheSheet() async {
        let model = await model()
        var editor = model.editor(target: .machine(Self.dev))
        editor.program = "/tmp/notes.txt"
        editor.set(.observe, true)
        access.failGrants(.invalidInput("/tmp/notes.txt cannot be read as a program: not signed"))

        #expect(!(await save(&editor, in: model)))

        guard case .refused(let explanation)? = editor.problem else {
            Issue.record("no explanation: \(String(describing: editor.problem))")
            return
        }
        #expect(explanation.description.contains("cannot be read as a program") && editor.program == "/tmp/notes.txt")
    }

    // An unidentified agent keeps nothing past its session, and programs in a machine have their own switch.
    @Test func theEditorOffersOnlyAgentsThatCanKeepAGrant() async {
        access.permissionsShown.clients += [
            KnownClient(client: Self.unidentified, firstSeen: Self.now, lastSeen: Self.now),
            KnownClient(client: Self.guest, firstSeen: Self.now, lastSeen: Self.now),
        ]
        let model = await model()
        #expect(model.editableClients.map(\.client.key) == [Self.claude.key, Self.helper.key])
        var editor = model.editor(for: Self.unidentified, target: .machine(Self.dev))
        editor.set(.observe, true)
        #expect(editor.durations.isEmpty && !editor.canSave)
    }

    @Test func theEditorOffersMachinesInTheLibrarysOrder() async {
        access.permissionsShown.machineNames[VirtualMachineID()] = "dev10"
        access.permissionsShown.machineNames[VirtualMachineID()] = "dev9"
        let model = await model()
        #expect(model.machines.map(\.name) == ["dev", "dev9", "dev10", "made", "made-2", "other"])
    }

    @Test func theEditorStartsFromEachScopesOwnTime() async {
        let model = await model()
        let editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        #expect(editor.values.scopes == [.observe, .input] && editor.values.duration == .always)
        #expect(!editor.isNew && !editor.sessionOnly && editor.isMixed)
        #expect(editor.lasting == [.observe: .always, .input: .until(Self.now.addingTimeInterval(3600))])
    }

    @Test func saveIsOffUntilSomethingChanges() async {
        let model = await model()
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        #expect(!editor.canSave)
        editor.set(.execUser, true)
        #expect(editor.canSave)
        editor.set(.execUser, false)
        #expect(!editor.canSave)
        editor.values.duration = .day
        #expect(!editor.canSave, "while the scopes last differently the duration is for what is ticked now")
        #expect(!model.editor().canSave, "a new grant needs a client, a target and a scope")
    }

    // With mixed durations, Save sends what changed, so what each scope had and what the client got elsewhere
    // stays.
    @Test func savingSendsOnlyWhatChanged() async {
        let model = await model()
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        editor.set(.input, false)
        editor.set(.execUser, true)
        editor.values.duration = .day
        #expect(!editor.replaces)
        #expect(await save(&editor, in: model))
        #expect(
            access.revokes == [
                RevokeRequest(client: Self.claude.key, target: .machine(Self.dev.description), scopes: [.input])
            ])
        #expect(
            access.grants == [
                GrantRequest(
                    client: Self.claude.key, target: .machine(Self.dev.description), scopes: [.execUser],
                    duration: .day, replacing: false)
            ])
    }

    @Test func anEditorOpenWhileAGrantCameKeepsIt() async {
        let model = await model()
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        access.permissionsShown.grants.append(Self.grant(Self.claude, .machine(Self.dev), [.snapshots]))
        editor.set(.execUser, true)
        #expect(await save(&editor, in: model))
        #expect(access.grants.map(\.scopes) == [[.execUser]] && access.grants.first?.replacing == false)
        #expect(access.revokes.isEmpty)
    }

    // Folders go with copies, so other folders give copies again in place of the copies there, after a read that shows
    // nothing changed since the sheet opened; what else it may do stays.
    @Test func aFolderChangeGivesCopiesAgainAfterACheck() async throws {
        let folder = FolderAllowance(path: "/Users/alex/Projects", readOnly: true)
        access.permissionsShown.grants = [
            Self.grant(Self.claude, .machine(Self.dev), [.observe, .hostTransfer], folders: [folder])
        ]
        let model = await model()
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        editor.add(folder: "/Users/alex/Downloads")
        editor.add(folder: "/Users/alex/Downloads")
        editor.setReadOnly(false, folder: "/Users/alex/Projects")
        #expect(editor.values.folders.map(\.path) == ["/Users/alex/Projects", "/Users/alex/Downloads"])
        #expect(editor.refolds && !editor.replaces)

        access.permissionsShown.grants.append(Self.grant(Self.claude, .machine(Self.dev), [.snapshots]))
        #expect(!(await save(&editor, in: model)))
        #expect(editor.problem == .changedElsewhere && access.grants.isEmpty && access.revokes.isEmpty)
        #expect(editor.values.folders.count == 2, "what the person changed stays")
        #expect(editor.values.scopes == [.observe, .hostTransfer, .snapshots], "on what changed elsewhere")

        #expect(await save(&editor, in: model))
        #expect(
            access.revokes == [
                RevokeRequest(client: Self.claude.key, target: .machine(Self.dev.description), scopes: [.hostTransfer])
            ])
        #expect(
            access.grants == [
                GrantRequest(
                    client: Self.claude.key, target: .machine(Self.dev.description), scopes: [.hostTransfer],
                    folders: [
                        FolderAllowance(path: "/Users/alex/Projects", readOnly: false),
                        FolderAllowance(path: "/Users/alex/Downloads", readOnly: true),
                    ], duration: .always, replacing: false)
            ])
    }

    // Copies for 24 Hours beside scopes that last otherwise: other folders give copies 24 Hours again, from the Save,
    // and observe and input keep their own times. A Save whose revoke went through keeps copies ticked.
    @Test func aFolderChangeKeepsWhatElseLasts() async throws {
        let copiesEnd = Self.now.addingTimeInterval(7200)
        access.permissionsShown.grants = [
            Self.grant(Self.claude, .machine(Self.dev), [.observe]),
            Self.grant(Self.claude, .machine(Self.dev), [.input], expires: Self.now.addingTimeInterval(3600)),
            Self.grant(
                Self.claude, .machine(Self.dev), [.hostTransfer], expires: copiesEnd,
                folders: [FolderAllowance(path: "/Users/alex/Projects", readOnly: true)]),
        ]
        let model = await model()
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        #expect(editor.isMixed && editor.values.duration == .always)
        editor.add(folder: "/Users/alex/Downloads")
        #expect(editor.refolds && !editor.replaces && editor.copiesDuration == .day)
        let folders = [
            FolderAllowance(path: "/Users/alex/Projects", readOnly: true),
            FolderAllowance(path: "/Users/alex/Downloads", readOnly: true),
        ]
        #expect(
            editor.changes == [
                .revoke([.hostTransfer]), .grant([.hostTransfer], folders: folders, duration: .day, replacing: false),
            ])

        access.failGrants(.serviceUnreachable("The connection to OSMates' background service was lost."))
        #expect(!(await save(&editor, in: model)))
        #expect(model.rows(on: Self.dev).first?.scopes == [.observe, .input], "the revoke went through")
        #expect(editor.values.scopes.contains(.hostTransfer) && editor.values.folders == folders)
        #expect(editor.values.duration == .day, "copies ticked anew keep 24 Hours")
        access.failGrants(nil)
        #expect(await save(&editor, in: model))
        #expect(
            access.grants == [
                GrantRequest(
                    client: Self.claude.key, target: .machine(Self.dev.description), scopes: [.hostTransfer],
                    folders: folders, duration: .day, replacing: false)
            ])
        #expect(access.revokes.map(\.scopes) == [[.hostTransfer]])
    }

    @Test func aFolderGoesByItsPath() async {
        let model = await model()
        var editor = model.editor(for: Self.claude, target: .machine(Self.other))
        editor.set(.hostTransfer, true)
        editor.add(folder: "/a")
        editor.add(folder: "/b")
        editor.remove(folder: "/a")
        editor.setReadOnly(false, folder: "/b")
        #expect(editor.values.folders == [FolderAllowance(path: "/b", readOnly: false)])
        editor.set(.hostTransfer, false)
        #expect(editor.values.folders.isEmpty)
    }

    // Observe always and input for 24 Hours: copies with a folder are added for the time chosen, and the others keep
    // theirs.
    @Test func addingCopiesKeepsWhatElseLasts() async {
        let model = await model()
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        editor.set(.hostTransfer, true)
        editor.add(folder: "/Users/alex/Projects")
        #expect(!editor.replaces && !editor.refolds && editor.values.duration == .always)
        #expect(await save(&editor, in: model))
        #expect(
            access.grants == [
                GrantRequest(
                    client: Self.claude.key, target: .machine(Self.dev.description), scopes: [.hostTransfer],
                    folders: [FolderAllowance(path: "/Users/alex/Projects", readOnly: true)], duration: .always,
                    replacing: false)
            ])
        #expect(access.revokes.isEmpty)
    }

    // Unticking copies revokes copies alone, which takes their folders; observe and input keep their times.
    @Test func removingCopiesKeepsWhatElseLasts() async throws {
        let inputEnd = Self.now.addingTimeInterval(3600)
        access.permissionsShown.grants = [
            Self.grant(
                Self.claude, .machine(Self.dev), [.observe, .hostTransfer],
                folders: [FolderAllowance(path: "/Users/alex/Projects", readOnly: true)]),
            Self.grant(Self.claude, .machine(Self.dev), [.input], expires: inputEnd),
        ]
        let model = await model()
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        editor.set(.hostTransfer, false)
        #expect(!editor.replaces && !editor.refolds && editor.changes == [.revoke([.hostTransfer])])
        #expect(await save(&editor, in: model))
        #expect(access.grants.isEmpty)
        let row = try #require(model.rows(on: Self.dev).first)
        #expect(row.scopes == [.observe, .input] && row.folders.isEmpty)
        #expect(row.lasting == [.observe: .always, .input: .until(inputEnd)])
    }

    // Unticking everything revokes what the sheet saw; a scope given there while it was open stays.
    @Test func untickingEverythingRevokesWhatTheSheetSaw() async {
        let model = await model()
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        access.permissionsShown.grants.append(Self.grant(Self.claude, .machine(Self.dev), [.snapshots]))
        editor.set(.observe, false)
        editor.set(.input, false)
        #expect(editor.revokes && editor.canSave)
        #expect(await save(&editor, in: model))
        #expect(
            access.revokes == [
                RevokeRequest(
                    client: Self.claude.key, target: .machine(Self.dev.description), scopes: [.observe, .input])
            ])
        #expect(access.grants.isEmpty)
        #expect(model.rows(on: Self.dev).map(\.scopes) == [[.snapshots]])
    }

    func waitForHeldReads(_ count: Int) async throws {
        for _ in 0..<500 where access.heldReads < count {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(access.heldReads == count)
    }

    // A refresh that starts while Save reads keeps Save's read out of the list, not out of Save's check.
    @Test func aSaveChecksItsOwnReadWhileALaterOneWaits() async throws {
        let folder = FolderAllowance(path: "/Users/alex/Projects", readOnly: true)
        access.permissionsShown.grants = [
            Self.grant(Self.claude, .machine(Self.dev), [.observe, .hostTransfer], folders: [folder])
        ]
        let model = await model()
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        editor.setReadOnly(false, folder: folder.path)
        #expect(editor.refolds)
        access.permissionsShown.grants = [
            Self.grant(Self.claude, .machine(Self.dev), [.hostTransfer], folders: [folder])
        ]

        access.holdsReads = true
        let saving = Task { [editor] in
            var editor = editor
            let saved = await model.save(&editor)
            return (saved, editor)
        }
        try await waitForHeldReads(1)
        let refreshing = Task { await model.load() }
        try await waitForHeldReads(2)
        access.holdsReads = false
        access.releaseRead()
        let (saved, after) = await saving.value
        access.releaseRead()
        await refreshing.value

        #expect(!saved && after.problem == .changedElsewhere)
        #expect(access.grants.isEmpty, "observe was revoked elsewhere, so no replacing grant gives it back")
        #expect(after.values.scopes == [.hostTransfer])
    }

    // A change elsewhere to the duration the person left as it was becomes the duration Save sends.
    @Test func aChangeElsewhereKeepsADurationThePersonLeft() async throws {
        let folder = FolderAllowance(path: "/Users/alex/Projects", readOnly: true)
        access.permissionsShown.grants = [
            Self.grant(Self.claude, .machine(Self.dev), [.observe, .hostTransfer], folders: [folder])
        ]
        let model = await model()
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        editor.add(folder: "/Users/alex/Downloads")
        #expect(editor.values.duration == .always)
        access.permissionsShown.grants = [
            Self.grant(
                Self.claude, .machine(Self.dev), [.observe, .hostTransfer], expires: Self.now.addingTimeInterval(3600),
                folders: [folder])
        ]
        #expect(!(await save(&editor, in: model)))
        #expect(editor.problem == .changedElsewhere && editor.values.duration == .day)
        #expect(await save(&editor, in: model))
        let sent = try #require(access.grants.first)
        #expect(!sent.replacing && sent.scopes == [.hostTransfer] && sent.duration == .day && sent.folders.count == 2)
        #expect(access.revokes.map(\.scopes) == [[.hostTransfer]])
    }

    // A Save whose revoke went through and whose grant failed starts the next one from what osmatesd has now.
    @Test func aSaveThatWentThroughInPartStartsFromWhatChanged() async {
        let model = await model()
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        editor.set(.input, false)
        editor.set(.execUser, true)
        access.failGrants(.serviceUnreachable("The connection to OSMates' background service was lost."))
        #expect(!(await save(&editor, in: model)))
        #expect(access.revokes.map(\.scopes) == [[.input]] && access.grants.isEmpty)
        #expect(editor.start?.scopes == [.observe] && editor.values.scopes == [.observe, .execUser])
        #expect(editor.values.duration == .always && !editor.isMixed)

        access.failGrants(nil)
        editor.set(.input, true)
        #expect(editor.changes == [.grant([.input, .execUser], folders: [], duration: .always, replacing: false)])
        editor.set(.input, false)
        editor.set(.execUser, false)
        #expect(!editor.canSave, "input is revoked already")
    }

    @Test func aSessionOnlyClientSaysSaveKeepsIt() async {
        let model = await model()
        var editor = model.editor(for: Self.helper, target: .machine(Self.other))
        #expect(editor.sessionOnly && editor.canSave)
        #expect(editor.values.duration == .day)
        #expect(await save(&editor, in: model))
        #expect(access.grants.first?.duration == .day && access.grants.first?.replacing == true)
    }

    @Test func aDurationChosenWhileScopesLastAlikeReplacesThem() async {
        let model = await model()
        var editor = model.editor(for: Self.claude, target: .newMachines)
        #expect(!editor.isMixed && editor.values.duration == .always)
        editor.values.duration = .day
        #expect(editor.replaces)
        #expect(await save(&editor, in: model))
        #expect(
            access.grants == [
                GrantRequest(
                    client: Self.claude.key, target: .newMachines, scopes: [.lifecycle], duration: .day,
                    replacing: true)
            ])
    }

    @Test func newMachinesTakeOnlyLifecycle() async {
        let model = await model()
        var editor = model.editor(for: Self.claude)
        editor.set(.observe, true)
        editor.target = .newMachines
        #expect(editor.values.scopes.isSubset(of: [.lifecycle]) && editor.offeredScopes == [.lifecycle])
        editor.set(.input, true)
        #expect(!editor.values.scopes.contains(.input))
        let fresh = GrantEditor(client: Self.claude, target: .newMachines)
        #expect(fresh.values.scopes == [.lifecycle])
    }

    @Test func durationsFollowTheSignature() async {
        let model = await model()
        #expect(model.editor(for: Self.claude).durations == [.day, .always])
        var editor = model.editor(for: Self.helper)
        #expect(editor.durations == [.day] && editor.values.duration == .day)
        editor.client = Self.claude
        #expect(editor.durations == [.day, .always])
        editor.values.duration = .always
        editor.client = Self.helper
        #expect(editor.values.duration == .day)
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

    // Allow an Agent… on a machine where the picked client has grants edits them, so Save keeps what stays ticked.
    @Test func pickingAClientStartsFromWhatItHasThere() async {
        let model = await model()
        var editor = model.editor(target: .machine(Self.dev))
        #expect(editor.picksClient && editor.isNew)
        editor.client = Self.claude
        editor = model.loaded(editor)
        #expect(!editor.isNew && editor.values.scopes == [.observe, .input] && !editor.canSave)
        editor.set(.execUser, true)
        #expect(await save(&editor, in: model))
        #expect(
            access.grants == [
                GrantRequest(
                    client: Self.claude.key, target: .machine(Self.dev.description), scopes: [.execUser],
                    duration: .always, replacing: false)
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
        #expect(await save(&editor, in: model))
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
        #expect(await save(&editor, in: model))
        #expect(access.grants.first?.duration == .day)
    }

    // A grant that ends while Permissions shows goes at the next read, though osmatesd lists it the same.
    @Test func aGrantThatEndsGoesAtTheNextRead() async {
        let clock = Locked(Self.now)
        access.permissionsShown.grants = [
            Self.grant(Self.claude, .machine(Self.dev), [.observe]),
            Self.grant(Self.claude, .machine(Self.dev), [.input], expires: Self.now.addingTimeInterval(60)),
        ]
        let model = PermissionsModel(access: access, now: { clock.value })
        await model.load()
        #expect(model.rows(on: Self.dev).map(\.scopes) == [[.observe, .input]])
        let changed = Locked(false)
        withObservationTracking {
            _ = model.groups
        } onChange: {
            changed.withLock { $0 = true }
        }
        clock.withLock { $0 = Self.now.addingTimeInterval(61) }
        await model.load()
        #expect(changed.value)
        #expect(model.rows(on: Self.dev).map(\.scopes) == [[.observe]])
    }

    // Two 24 Hours grants made at different times end at different times: each scope shows its own end.
    @Test func twoEndsOf24HoursLastDifferently() async {
        let first = Self.now.addingTimeInterval(3600)
        let second = Self.now.addingTimeInterval(7200)
        access.permissionsShown.grants = [
            Self.grant(Self.claude, .machine(Self.dev), [.observe], expires: first),
            Self.grant(Self.claude, .machine(Self.dev), [.input], expires: second),
        ]
        let model = await model()
        let row = model.rows(on: Self.dev).first
        #expect(row?.isMixed == true && row?.duration == .day)
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        #expect(editor.isMixed && editor.lasting == [.observe: .until(first), .input: .until(second)])
        editor.set(.hostTransfer, true)
        editor.add(folder: "/Users/alex/Projects")
        #expect(
            editor.changes == [
                .grant(
                    [.hostTransfer], folders: [FolderAllowance(path: "/Users/alex/Projects", readOnly: true)],
                    duration: .day, replacing: false)
            ], "each end stays")
    }

    @Test func anExpiredGrantGivesNothingAndShowsNowhere() async {
        access.permissionsShown.grants = [
            Self.grant(Self.claude, .machine(Self.dev), [.observe]),
            Self.grant(Self.claude, .machine(Self.dev), [.execAdmin], expires: Self.now.addingTimeInterval(-60)),
            Self.grant(Self.claude, .machine(Self.other), [.input], expires: Self.now.addingTimeInterval(-60)),
        ]
        let model = await model()
        let claude = model.groups.first { $0.known.client == Self.claude }
        #expect(claude?.targets.map(\.target) == [.machine(Self.dev), .newMachines])
        #expect(claude?.targets.map(\.hasGrants) == [true, false], "where “made” gets its access allows nothing")
        #expect(claude?.targets.first?.scopes == [.observe] && claude?.targets.first?.until == nil)
        #expect(model.editor(for: Self.claude, target: .machine(Self.dev)).values.scopes == [.observe])
        #expect(model.editor(for: Self.claude, target: .machine(Self.other)).isNew)
    }

    // A Save that failed says why in the sheet; a revoke that failed in the window's alert.
    @Test func aFailureStaysWhereItHappened() async throws {
        let model = await model()
        access.fail(.invalidInput("OSMates has not seen a client called helper."))
        var editor = model.editor(for: Self.claude, target: .machine(Self.dev))
        editor.set(.snapshots, true)
        #expect(!(await save(&editor, in: model)))
        guard case .refused(let explanation)? = editor.problem else {
            Issue.record("no explanation: \(String(describing: editor.problem))")
            return
        }
        #expect(explanation.description.contains("has not seen a client"))
        #expect(model.failure == nil)
        await model.revoke(client: Self.claude.key, target: .newMachines)
        let failure = try #require(model.failure)
        #expect(failure.action == .revoke)
        let recoverable = RecoverableFailure(title: "t", error: failure.error, performing: [])
        #expect(recoverable.recoverySuggestion?.contains("has not seen a client") == true)
    }

    // A read that fails after the first keeps the rows it had and says so; the next good one clears it.
    @Test func aLaterFailedReadKeepsTheRowsAndSaysSo() async {
        let model = await model()
        access.fail(.serviceUnreachable("The connection to OSMates' background service was lost."))
        await model.load()
        #expect(model.isLoaded && model.problem != nil && model.groups.count == 2)
        access.fail(nil)
        await model.load()
        #expect(model.problem == nil)
    }

    @Test func anEmptyListThatFailsLaterSaysSo() async {
        access.permissionsShown = AgentPermissions()
        let model = await model()
        access.fail(.serviceUnreachable("The connection to OSMates' background service was lost."))
        await model.load()
        #expect(model.isLoaded && model.problem != nil && model.permissions.clients.isEmpty)
        access.fail(nil)
        await model.load()
        #expect(model.problem == nil)
    }

    @Test func aFirstFailedReadIsNotLoaded() async {
        access.fail(.serviceUnreachable("The connection to OSMates' background service was lost."))
        let model = await model()
        #expect(!model.isLoaded && model.problem != nil && model.groups.isEmpty)
    }

    // While Permissions shows, a grant made on the command line shows without a click.
    @Test func followingReadsAgainUntilItsTaskEnds() async throws {
        let now = Self.now
        let model = PermissionsModel(
            access: access, now: { now }, timing: PermissionsModel.Timing(refresh: .milliseconds(10)))
        let following = Task { await model.follow() }
        defer { following.cancel() }
        for _ in 0..<500 where !model.isLoaded {
            try await Task.sleep(for: .milliseconds(10))
        }
        access.permissionsShown.grants.append(Self.grant(Self.helper, .machine(Self.dev), [.snapshots]))
        for _ in 0..<500 where model.rows(on: Self.dev).count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.rows(on: Self.dev).map(\.client) == [Self.claude.key, Self.helper.key])
        following.cancel()
        await following.value
    }
}
