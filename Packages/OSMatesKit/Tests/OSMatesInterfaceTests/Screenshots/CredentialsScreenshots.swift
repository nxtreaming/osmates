import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

// No shot holds a value (ADR-0107 point 17, ADR-0160).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct CredentialsScreenshots {
    let screenshots = Screenshots()
    let store = FakeMachineStore()
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue
    let memory = MachineSettingsMemory(suite: "com.osmates.tests.screenshots.\(UUID().uuidString)")
    static let size = CGSize(width: 820, height: 640)
    static let narrow = CGSize(width: 460, height: 470)
    static let sheet = CGSize(width: 540, height: 640)
    static let smallSheet = CGSize(width: 460, height: 420)
    static let settings = CGSize(width: 760, height: 520)
    static let value = Data("ghp_4f2a9c0e1b7d58aa".utf8)

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(),
            library: .fake(store: store, defaultUser: "alex", macName: "studio"), hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            credentials: CredentialLibrary(store: FakeCredentialStore()))
        jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
    }

    func machine(_ name: String) async throws -> MachineConfiguration {
        var request = MachineRequest(
            name: name, image: "debian-13", cpuCount: 4, memorySize: 4 << 30, diskSize: 64 << 30)
        request.egress = EgressPolicy(
            mode: .allowlist, rules: [try EgressRule("preset:github"), try EgressRule("registry.npmjs.org")])
        return try await supervisor.createMachine(request)
    }

    // gh on two machines, one for a day and one until it stops, and npm on none.
    func fixtures() async throws -> (debian: MachineConfiguration, model: CredentialsModel) {
        let debian = try await machine("debian")
        _ = try await machine("ubuntu")
        _ = try await supervisor.addCredential(
            CredentialRequest(
                name: "gh",
                uses: [
                    CredentialUse(
                        host: CredentialHost(name: "api.github.com"),
                        place: .header(field: "Authorization", prefix: "Bearer ")),
                    CredentialUse(host: CredentialHost(name: "github.com"), place: .basic),
                ], variable: "GH_TOKEN"), value: Self.value)
        _ = try await supervisor.addCredential(
            CredentialRequest(
                name: "npm",
                uses: [
                    CredentialUse(
                        host: CredentialHost(name: "registry.npmjs.org"),
                        place: .header(field: "Authorization", prefix: "Bearer "))
                ],
                variable: "NPM_TOKEN"), value: Self.value)
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: "debian"))
        _ = try await supervisor.grantCredential(
            CredentialGrantRequest(credential: "gh", machine: "ubuntu", lifetime: .untilStop, includesClones: true))
        let model = CredentialsModel(service: supervisor)
        await model.load()
        return (debian, model)
    }

    func machines() async throws -> [(id: VirtualMachineID, name: String)] {
        try await supervisor.library().machines.compactMap { listed in
            listed.configuration.map { (id: $0.id, name: $0.name) }
        }
    }

    func expect(_ view: some View, _ surface: String, _ state: String, size: CGSize, small: CGSize) async throws {
        let shots = LibraryShots(screenshots: screenshots, surface: surface)
        try await shots.expect(view, state, size: size)
        try await shots.expect(view, state, small: true, size: small)
    }

    @Test func list() async throws {
        let (debian, model) = try await fixtures()
        let machines = try await machines()
        try await expect(
            CredentialsView(model: model, machines: machines), "credentials", "granted", size: Self.size,
            small: Self.narrow)

        model.machine = debian.id
        try await expect(
            CredentialsView(model: model, machines: machines), "credentials", "machine-filter", size: Self.size,
            small: Self.narrow)
        model.machine = nil

        let free = AccountModel(source: FakeEditionSource(.free(.builtFromSource)))
        await free.refresh()
        try await expect(
            CredentialsView(model: model, machines: machines).environment(free), "credentials", "free",
            size: Self.size, small: Self.narrow)

        let empty = CredentialsModel(
            service: VirtualMachineSupervisor(
                networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(),
                library: .fake(store: FakeMachineStore()),
                hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
                credentials: CredentialLibrary(store: FakeCredentialStore())))
        await empty.load()
        try await expect(
            CredentialsView(model: empty, machines: machines), "credentials", "empty", size: Self.size,
            small: Self.narrow)
    }

    // The sheets as they open, with an empty value: a shot never draws one.
    @Test func sheets() async throws {
        let (debian, model) = try await fixtures()
        let machines = try await machines()
        var editor = CredentialEditor()
        editor.name = "openai"
        editor.uses[0].host = "api.openai.com"
        editor.variable = "OPENAI_API_KEY"
        try await expect(
            CredentialEditorView(model: model, editor: editor, perform: { _ in }, done: {}), "credential-editor",
            "add", size: Self.sheet, small: Self.smallSheet)

        let gh = try #require(model.credentials.first { $0.name == "gh" })
        var change = try #require(model.editor(changing: gh.id))
        change.uses[1].host = "gist.github.com"
        try await expect(
            CredentialEditorView(model: model, editor: change, perform: { _ in }, done: {}), "credential-editor",
            "change-hosts", size: Self.sheet, small: Self.smallSheet)

        try await expect(
            CredentialGrantView(
                model: model, editor: model.grantEditor(credential: gh.id), machines: machines, perform: { _ in },
                done: {}), "credential-grant", "choose-machine", size: Self.sheet, small: Self.smallSheet)
        var refused = model.grantEditor(credential: gh.id, machine: debian.id)
        refused.problem = ServiceError.credentialHostNotAllowed(host: "api.github.com", machine: "debian").explanation
        try await expect(
            CredentialGrantView(model: model, editor: refused, machines: machines, perform: { _ in }, done: {}),
            "credential-grant", "renew-refused", size: Self.sheet, small: Self.smallSheet)
    }

    @Test func machineSettings() async throws {
        let (debian, _) = try await fixtures()
        let model = MachineSettingsModel(
            machine: debian.id, service: supervisor, jobs: jobs, memory: memory, requestedPane: .agents,
            credentials: supervisor)
        #expect(await model.load())
        let host = MachineSettingsHost(
            screen: MachineSettingsHost.Screen(width: 1512, height: 982, visibleWidth: 1512, visibleHeight: 945))
        let view = MachineSettingsView(model: model, host: host)
        for (size, small) in [(Self.settings, false), (CGSize(width: 640, height: 440), true)] {
            let shots = try await screenshots.shoot(
                view, surface: "machine-settings-agents", state: "credentials", size: size, small: small)
            try #require(shots.count == Screenshots.Appearance.allCases.count)
            for shot in shots {
                #expect(!shot.windowWasShown && shot.png.count > 1_000, "\(shot.name)")
            }
        }
    }
}
