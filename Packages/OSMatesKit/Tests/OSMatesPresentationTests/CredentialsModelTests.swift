import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// Over the real supervisor, so the rules and errors are the command line's (ADR-0160, ADR-0107 point 17).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct CredentialsModelTests {
    let networks = FakeNetworkProvider()
    let store = FakeMachineStore()
    let keychain = FakeCredentialStore()
    let edition = FakeEditionSource(.pro())
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    static let value = "ghp_4f2a9c0e1b7d58aa"
    static let github = EgressPolicy(mode: .allowlist, rules: [try! EgressRule("preset:github")])

    init() {
        library = .fake(store: store)
        supervisor = VirtualMachineSupervisor(
            networks: networks, launcher: FakeWorkerLauncher(), library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(running: [4242]), processIdentifier: 100, version: "1.0",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(50), stopTimeout: .milliseconds(300)),
            credentials: CredentialLibrary(store: keychain), editions: .over(edition))
    }

    @discardableResult
    func machine(_ name: String = "dev", egress: EgressPolicy? = github) async throws -> MachineConfiguration {
        var request = MachineRequest(
            name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        request.egress = egress
        return try await supervisor.createMachine(request)
    }

    // gh: a bearer token on api.github.com and Basic's password on github.com, as the guide's example.
    func githubEditor() -> CredentialEditor {
        var editor = CredentialEditor()
        editor.name = "gh"
        editor.uses[0].host = "api.github.com"
        editor.addUse()
        editor.uses[1].host = "github.com"
        editor.uses[1].place = .basic
        editor.variable = "GH_TOKEN"
        return editor
    }

    func added(_ model: CredentialsModel) async throws -> CredentialSummary {
        var editor = githubEditor()
        #expect(await model.add(&editor, value: Self.value))
        return try #require(model.credentials.first { $0.name == "gh" })
    }

    // Everything the app keeps of credentials, as text a search for the value reads.
    func kept(_ model: CredentialsModel, _ editors: Any...) -> String {
        var text = ""
        dump(model.credentials, to: &text)
        dump(model.failure.map { Explanation($0.error) }, to: &text)
        for editor in editors {
            dump(editor, to: &text)
        }
        return text
    }

    @Test func aValueGoesToTheStoreAndNowhereElse() async throws {
        let model = CredentialsModel(service: supervisor)
        await model.load()
        var editor = githubEditor()
        #expect(editor.canSave(value: Self.value))

        #expect(await model.add(&editor, value: Self.value))

        let credential = try #require(model.credentials.first)
        #expect(Array(keychain.values.values) == [Data(Self.value.utf8)])
        #expect(credential.name == "gh" && credential.variable == "GH_TOKEN")
        #expect(
            credential.uses == [
                CredentialUse(
                    host: CredentialHost(name: "api.github.com"),
                    place: .header(field: "Authorization", prefix: "Bearer ")),
                CredentialUse(host: CredentialHost(name: "github.com"), place: .basic),
            ])
        #expect(editor.problem == nil)
        #expect(!kept(model, editor).contains(Self.value))
        #expect(keychain.valueReads.isEmpty, "the app reads no value back")
        let listed = try await supervisor.credentials()
        #expect(listed.map(\.name) == ["gh"], "osmatesd lists what `osmates credential list` lists")
    }

    // A field shows the words osmatesd would refuse it with, and Save stays off until it reads.
    @Test func fieldsAreCheckedAsTheCommandLineChecksThem() {
        var editor = githubEditor()
        editor.name = "GitHub"
        #expect(editor.problem(of: .name) == .invalidName("GitHub"))
        editor.name = "gh"
        editor.uses[0].host = "*.github.com"
        #expect(editor.problem(of: .use(editor.uses[0].id)) == .invalidHost("*.github.com", .wildcard))
        editor.uses[0].host = "github.com"
        #expect(editor.problem(of: .use(editor.uses[0].id)) == .repeatedHost("github.com"))
        editor.uses[0].host = "api.github.com"
        editor.uses[0].field = "Content-Length"
        #expect(editor.problem(of: .use(editor.uses[0].id)) == .invalidPlace(.framingField("Content-Length")))
        editor.uses[0].field = "Authorization"
        editor.variable = "PATH"
        #expect(editor.problem(of: .variable) == .reservedVariable("PATH"))
        #expect(!editor.canSave(value: Self.value))
        editor.variable = "GH_TOKEN"

        #expect(editor.problem(of: .value, value: "short") == .valueTooShort(5))
        #expect(editor.problem(of: .value, value: "two words\t") == .valueHasControlCharacters)
        #expect(editor.problem(of: .value, value: " ghp_4f2a9c0e") == .valueHasOuterSpaces)
        #expect(!editor.canSave(value: "short") && !editor.canSave(value: ""))
        #expect(editor.canSave(value: Self.value))
        // A new field shows nothing until it has text.
        #expect(CredentialEditor().problem(of: .name) == nil && !CredentialEditor().canSave(value: Self.value))
    }

    @Test func aRefusalStaysInTheEditorAsOsmatesdWordsIt() async throws {
        let model = CredentialsModel(service: supervisor)
        _ = try await added(model)
        var again = githubEditor()
        again.variable = ""

        #expect(!(await model.add(&again, value: Self.value)))

        #expect(again.problem == ServiceError.credentialExists("gh").explanation)
        var shared = githubEditor()
        shared.name = "gh2"
        #expect(!(await model.add(&shared, value: Self.value)))
        #expect(shared.problem?.problem.description.contains("GH_TOKEN") == true, "one variable per credential")
        #expect(keychain.values.count == 1)
    }

    @Test func aChangeTakesTheValueOnlyWithNewHostsOrWhenAsked() async throws {
        let model = CredentialsModel(service: supervisor)
        let credential = try await added(model)
        var editor = try #require(model.editor(changing: credential.id))
        #expect(!editor.takesValue && !editor.canSave(value: ""), "nothing changed yet")

        editor.variable = "GITHUB_TOKEN"
        #expect(editor.canSave(value: ""))
        #expect(await model.change(&editor, value: ""))
        #expect(model.credential(credential.id)?.variable == "GITHUB_TOKEN")
        #expect(Array(keychain.values.values) == [Data(Self.value.utf8)], "the value stays")

        var hosts = try #require(model.editor(changing: credential.id))
        hosts.uses[1].host = "gist.github.com"
        #expect(hosts.takesValue && !hosts.canSave(value: ""), "new hosts take the value again")
        let newValue = "ghp_9e8d7c6b5a4f3e2d"
        #expect(hosts.canSave(value: newValue))
        #expect(await model.change(&hosts, value: newValue))
        #expect(model.credential(credential.id)?.uses.map(\.host.name) == ["api.github.com", "gist.github.com"])
        #expect(Array(keychain.values.values) == [Data(newValue.utf8)])

        var replace = try #require(model.editor(changing: credential.id))
        replace.replacesValue = true
        #expect(await model.change(&replace, value: Self.value))
        #expect(Array(keychain.values.values) == [Data(Self.value.utf8)])
        #expect(!kept(model, editor, hosts, replace).contains(Self.value) && !kept(model).contains(newValue))
    }

    @Test func grantsRenewsAndRevokesOnAMachine() async throws {
        let dev = try await machine()
        let now = Date.now
        let model = CredentialsModel(service: supervisor, now: { now })
        let credential = try await added(model)
        var grant = model.grantEditor(credential: credential.id)
        #expect(grant.fixesCredential && !grant.fixesMachine && !grant.canSave)
        grant.machine = dev.id

        #expect(await model.grant(&grant))

        let row = try #require(model.granted(on: dev.id).first)
        #expect(row.credential.id == credential.id && row.isActive)
        guard case .until(let end) = row.state else {
            Issue.record("\(row.state)")
            return
        }
        #expect(end.timeIntervalSince(row.grant.grantedAt) == 86_400, "24 Hours unless asked")
        #expect(try await library.machine(named: "dev").credentials?.first?.placeholder == row.grant.placeholder)

        var again = model.grantEditor(credential: credential.id, machine: dev.id)
        #expect(model.renews(again) && again.fixesCredential && again.fixesMachine)
        again.length = .untilStop
        again.includesClones = true
        #expect(await model.grant(&again))
        let renewed = try #require(model.granted(on: dev.id).first)
        #expect(renewed.state == .untilStop && renewed.grant.includesClones)
        #expect(renewed.grant.placeholder == row.grant.placeholder, "granting again keeps the placeholder")

        await model.revoke(credential.id, on: dev.id)
        #expect(model.failure == nil)
        #expect(model.granted(on: dev.id).isEmpty)
        #expect(try await library.machine(named: "dev").credentials == nil)
    }

    // The machine's network access decides, and the sheet says why as the command line does.
    @Test func aGrantTheNetworkAccessRefusesSaysWhy() async throws {
        let open = try await machine("open", egress: nil)
        let narrow = try await machine(
            "narrow", egress: EgressPolicy(mode: .allowlist, rules: [try EgressRule("github.com")]))
        let model = CredentialsModel(service: supervisor)
        let credential = try await added(model)

        var grant = model.grantEditor(credential: credential.id, machine: open.id)
        #expect(!(await model.grant(&grant)))
        #expect(grant.problem == ServiceError.credentialNeedsAllowlist(machine: "open").explanation)

        grant = model.grantEditor(credential: credential.id, machine: narrow.id)
        #expect(!(await model.grant(&grant)))
        #expect(
            grant.problem
                == ServiceError.credentialHostNotAllowed(host: "api.github.com", machine: "narrow").explanation)
        #expect(model.granted(on: open.id).isEmpty && model.granted(on: narrow.id).isEmpty)
    }

    // Adding, changing and granting need Pro with its actions; revoking and removing never do.
    @Test func withoutTheEditionOnlyRevokingAndRemovingWork() async throws {
        let dev = try await machine()
        let model = CredentialsModel(service: supervisor)
        let credential = try await added(model)
        var grant = model.grantEditor(credential: credential.id, machine: dev.id)
        #expect(await model.grant(&grant))
        let free = Entitlement.free(.builtFromSource)
        edition.set(free)
        let refusal = ServiceError.editionRequired(.proxyCredentials, free).explanation

        var other = githubEditor()
        other.name = "npm"
        other.variable = ""
        #expect(!(await model.add(&other, value: Self.value)))
        #expect(other.problem == refusal)
        #expect(other.problem?.actions == [.openPage(.plans), .accountSettings])
        var change = try #require(model.editor(changing: credential.id))
        change.replacesValue = true
        #expect(!(await model.change(&change, value: Self.value)))
        #expect(change.problem == refusal)
        var renew = model.grantEditor(credential: credential.id, machine: dev.id)
        #expect(!(await model.grant(&renew)))
        #expect(renew.problem == refusal)

        await model.revoke(credential.id, on: dev.id)
        #expect(model.failure == nil && model.granted(on: dev.id).isEmpty)
        await model.remove(credential.id)
        #expect(model.failure == nil && model.credentials.isEmpty && keychain.values.isEmpty)
    }

    @Test func removingRevokesOnEveryMachineFirst() async throws {
        let dev = try await machine()
        let web = try await machine("web")
        let model = CredentialsModel(service: supervisor)
        let credential = try await added(model)
        for machine in [dev, web] {
            var grant = model.grantEditor(credential: credential.id, machine: machine.id)
            #expect(await model.grant(&grant))
        }
        #expect(model.credential(credential.id)?.grants.map(\.machine) == ["dev", "web"])

        await model.remove(credential.id)

        #expect(model.credentials.isEmpty && keychain.values.isEmpty)
        #expect(try await library.machine(named: "dev").credentials == nil)
        #expect(try await library.machine(named: "web").credentials == nil)
    }

    @Test func revokingEverywhereKeepsTheCredential() async throws {
        let dev = try await machine()
        let model = CredentialsModel(service: supervisor)
        let credential = try await added(model)
        var grant = model.grantEditor(credential: credential.id, machine: dev.id)
        #expect(await model.grant(&grant))

        await model.revokeEverywhere(credential.id)

        #expect(model.credential(credential.id)?.grants.isEmpty == true)
        #expect(keychain.values.count == 1)
    }

    // A revoke that osmatesd refuses, as one another surface made first, is an alert, and the list reads again.
    @Test func aFailedRevokeSaysWhichAndReadsAgain() async throws {
        let dev = try await machine()
        let model = CredentialsModel(service: supervisor)
        let credential = try await added(model)
        var grant = model.grantEditor(credential: credential.id, machine: dev.id)
        #expect(await model.grant(&grant))
        _ = try await supervisor.revokeCredential(named: "gh", from: .machine("dev"))

        await model.revoke(credential.id, on: dev.id)

        let failure = try #require(model.failure)
        #expect(failure.action == .revoke && failure.credential == "gh" && failure.machine == "dev")
        #expect(
            Explanation(failure.error)
                == ServiceError.credentialNotGranted(credential: "gh", machine: "dev").explanation)
        #expect(model.granted(on: dev.id).isEmpty, "read again")
    }

    @Test func aGrantPastItsEndShowsExpired() async throws {
        let dev = try await machine()
        let clock = Locked(Date.now)
        let model = CredentialsModel(service: supervisor, now: { clock.value })
        let credential = try await added(model)
        var grant = model.grantEditor(credential: credential.id, machine: dev.id)
        grant.length = .hour
        #expect(await model.grant(&grant))
        guard case .until(let end) = try #require(model.granted(on: dev.id).first).state else {
            Issue.record("not timed")
            return
        }

        clock.withLock { $0 = end.addingTimeInterval(1) }

        let row = try #require(model.granted(on: dev.id).first)
        #expect(row.state == .expired(end) && !row.isActive)
    }

    @Test func theMachinePickerAndTheSearchNarrowTheList() async throws {
        let dev = try await machine()
        _ = try await machine("web")
        let model = CredentialsModel(service: supervisor)
        let gh = try await added(model)
        var npm = CredentialEditor()
        npm.name = "npm"
        npm.uses[0].host = "registry.npmjs.org"
        #expect(await model.add(&npm, value: Self.value))
        var grant = model.grantEditor(credential: gh.id, machine: dev.id)
        #expect(await model.grant(&grant))

        #expect(model.listed(matching: "").map(\.name) == ["gh", "npm"])
        #expect(model.listed(matching: "npmjs").map(\.name) == ["npm"])
        #expect(model.listed(matching: "GH_TOKEN").map(\.name) == ["gh"])
        #expect(model.listed(matching: "dev").map(\.name) == ["gh"], "by the machine a grant names")
        model.machine = dev.id
        #expect(model.listed(matching: "").map(\.name) == ["gh"])
        #expect(model.listed(matching: "npm").isEmpty)
        let filter = model.machineFilter(library: [(id: dev.id, name: "dev")])
        #expect(filter.choice(for: dev.id).id == dev.id)
    }

    // A credential the command line adds shows while the list is open.
    @Test func followingReadsAgainUntilItsTaskEnds() async throws {
        let model = CredentialsModel(service: supervisor, timing: CredentialsModel.Timing(refresh: .milliseconds(20)))
        let following = Task { await model.follow() }
        defer { following.cancel() }
        _ = try await supervisor.addCredential(
            CredentialRequest(
                name: "cli", uses: [CredentialUse(host: CredentialHost(name: "example.com"), place: .basic)]),
            value: Data(Self.value.utf8))
        for _ in 0..<200 where model.credentials.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.credentials.map(\.name) == ["cli"])
    }

    // Machine Settings > Agents lists what is granted to its machine, and a grant made elsewhere shows on its event.
    @Test func aMachinesSettingsShowItsGrants() async throws {
        let dev = try await machine()
        _ = try await supervisor.addCredential(
            CredentialRequest(
                name: "gh", uses: [CredentialUse(host: CredentialHost(name: "api.github.com"), place: .basic)]),
            value: Data(Self.value.utf8))
        let settings = MachineSettingsModel(
            machine: dev.id, service: ForwardingService(supervisor),
            jobs: JobQueue(
                service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem()),
            memory: MachineSettingsMemory(suite: "com.osmates.tests.settings.\(UUID().uuidString)"),
            timing: MachineSettingsModel.Timing(eventWait: .milliseconds(50), retry: .milliseconds(20)),
            credentials: supervisor)
        let credentials = try #require(settings.credentials)
        #expect(await settings.load())
        #expect(credentials.granted(on: dev.id).isEmpty && credentials.credentials.count == 1)
        let following = Task { await settings.run() }
        defer { following.cancel() }

        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "dev"))

        for _ in 0..<200 where credentials.granted(on: dev.id).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(credentials.granted(on: dev.id).map(\.credential.name) == ["gh"])
        #expect(!kept(credentials).contains(Self.value))
    }
}
