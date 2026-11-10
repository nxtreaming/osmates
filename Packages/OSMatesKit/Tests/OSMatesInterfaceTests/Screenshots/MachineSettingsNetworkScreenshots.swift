import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

// The Network, Sharing, Snapshots and Agents panes stopped, running and unreachable, at the window's default and
// smallest sizes; Add Destination, New Network and the two questions as their content draws. A sheet's buttons are its
// presentation's, which does not draw here.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct MachineSettingsNetworkScreenshots {
    let screenshots = Screenshots()
    let store = FakeMachineStore()
    let control = FakeMachineControl(display: DisplaySpec(width: 2560, height: 1600, scale: 2))
    let supervisor: VirtualMachineSupervisor
    let service: TracedService
    let jobs: JobQueue
    let memory = MachineSettingsMemory(suite: "com.osmates.tests.screenshots.\(UUID().uuidString)")
    let recordings = FakeRecordingStore()
    static let ideal = CGSize(width: 760, height: 520)
    static let smallest = CGSize(width: 640, height: 440)
    static let gib: UInt64 = 1 << 30
    static let agent = AgentClient(key: "team:EXAMPLE123", kind: .team, name: "Build Agent", organization: "Example")

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(),
            library: .fake(store: store, defaultUser: "alex", macName: "studio"), hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        service = TracedService(supervisor)
        jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
    }

    // On Virtualization.framework, on a shared network, its access limited to a preset and two destinations, with a
    // forward and two shares.
    func debian() async throws -> MachineConfiguration {
        var machine = try await supervisor.createMachine(
            MachineRequest(
                name: "debian", image: "debian-13", cpuCount: 4, memorySize: 4 * Self.gib, diskSize: 64 * Self.gib))
        machine.network = NetworkChoice.shared(name: "lab").attachment(keeping: machine.network)
        machine.egress = EgressPolicy(
            mode: .allowlist,
            rules: [
                try EgressRule(transport: nil, destination: .preset(.github)), try EgressRule("example.com"),
                try EgressRule("tcp 10.0.0.0/8:8080"),
            ])
        machine.forwards = [PortForward(hostPort: 8080, guestPort: 80)]
        machine.shares = [
            SharedFolder(name: "src", folder: URL(filePath: "/Users/alex/src"), readOnly: false),
            SharedFolder(name: "Documents", folder: URL(filePath: "/Users/alex/Documents"), readOnly: true),
        ]
        machine.recording = .on
        try await store.update(machine)
        return machine
    }

    // On the engine, sharing the clipboard both ways.
    func windows() async throws -> MachineConfiguration {
        var machine = try await supervisor.createMachine(
            MachineRequest(
                name: "windows", image: "debian-13", cpuCount: 4, memorySize: 8 * Self.gib, diskSize: 64 * Self.gib))
        machine.operatingSystem = .windows
        machine.processor = .standard
        machine.display = DisplaySpec(width: 2560, height: 1600, scale: 2)
        machine.clipboard = .both
        machine.shares = [SharedFolder(name: "src", folder: URL(filePath: "/Users/alex/src"), readOnly: false)]
        try await store.update(machine)
        return machine
    }

    func run(_ machine: some ConfigurableMachine) async throws {
        control.forwardStatuses = (machine.forwards ?? []).map {
            ForwardStatus(forward: $0, state: .listening, connections: 1)
        }
        control.reportedShares = machine.shares.map { ShareStatus(share: $0) }
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
    }

    // Snapshots the policy counts.
    func history(of machine: MachineConfiguration) async throws {
        for _ in 0..<3 {
            let snapshot = try await supervisor.takeSnapshot(
                of: machine, origin: .schedule(.hourly), includingMemory: false)
            await store.setReclaimable(2 * Self.gib, of: snapshot.id)
        }
    }

    // An agent that may use the machine.
    func access(to machine: some ConfiguredMachine) -> FakeAgentAccess {
        FakeAgentAccess(
            AgentPermissions(
                clients: [KnownClient(client: Self.agent, firstSeen: .now, lastSeen: .now)],
                grants: [
                    PermissionGrant(
                        clientKey: Self.agent.key, target: .machine(machine.id), scopes: [.observe, .input, .execUser])
                ]))
    }

    func model(_ machine: some ConfiguredMachine, pane: MachineSettingsPane) async throws -> MachineSettingsModel {
        let model = MachineSettingsModel(
            machine: machine.id, service: service, jobs: jobs, memory: memory, requestedPane: pane,
            recordings: RecordingReader(store: recordings), access: access(to: machine))
        #expect(await model.load())
        await model.agents?.load()
        return model
    }

    static let host = MachineSettingsHost(
        screen: MachineSettingsHost.Screen(width: 1512, height: 982, visibleWidth: 1512, visibleHeight: 945))

    func shoot(_ model: MachineSettingsModel, _ surface: String, _ state: String) async throws {
        let view = MachineSettingsView(model: model, host: Self.host)
        try expectDrawn(await screenshots.shoot(view, surface: surface, state: state, size: Self.ideal))
        try expectDrawn(await screenshots.shoot(view, surface: surface, state: state, size: Self.smallest, small: true))
    }

    static let panes: [MachineSettingsPane] = [.network, .sharing, .snapshots, .agents]

    func panes(_ machine: MachineConfiguration, _ panes: [MachineSettingsPane]) async throws {
        try await history(of: machine)
        for pane in panes {
            try await shoot(try await model(machine, pane: pane), "machine-settings-\(pane.rawValue)", "stopped")
        }
        try await run(machine)
        for pane in panes {
            try await shoot(try await model(machine, pane: pane), "machine-settings-\(pane.rawValue)", "running")
        }
    }

    @Test func linuxPanes() async throws {
        try await panes(try await debian(), Self.panes)
    }

    @Test func windowsSharing() async throws {
        let windows = try await windows()
        try await shoot(try await model(windows, pane: .sharing), "machine-settings-sharing", "windows-stopped")
        try await run(windows)
        try await shoot(try await model(windows, pane: .sharing), "machine-settings-sharing", "windows-running")
    }

    // A Windows agent sandbox: the clipboard, shares and Open off (ADR-0082 point 12).
    @Test func agentSandbox() async throws {
        _ = try await windows()
        let sandbox = try await supervisor.cloneMachine(
            CloneRequest(source: "windows", name: "windows-sandbox", preset: .agentSandbox))
        try await run(sandbox)
        for pane in [MachineSettingsPane.sharing, .network] {
            try await shoot(try await model(sandbox, pane: pane), "machine-settings-\(pane.rawValue)", "agent-sandbox")
        }
    }

    // osmatesd went away after the window loaded.
    @Test func unreachable() async throws {
        let machine = try await debian()
        for pane in Self.panes {
            service.statusScript = .answers
            let model = try await model(machine, pane: pane)
            service.statusScript = .fails(
                .serviceUnreachable("The connection to OSMates' background service was lost."))
            #expect(await !model.load())
            try await shoot(model, "machine-settings-\(pane.rawValue)", "unreachable")
        }
    }

    static let sheet = CGSize(width: 460, height: 200)
    static let narrowSheet = CGSize(width: 360, height: 200)

    func shootSheet(_ view: some View, _ surface: String, _ state: String) async throws {
        try expectDrawn(await screenshots.shoot(view, surface: surface, state: state, size: Self.sheet))
        try expectDrawn(
            await screenshots.shoot(view, surface: surface, state: state, size: Self.narrowSheet, small: true))
    }

    @Test func addDestination() async throws {
        let model = try await model(try await debian(), pane: .network)
        try await shootSheet(AddDestinationSheet(model: model), "add-destination", "empty")
        try await shootSheet(
            AddDestinationSheet(model: model, text: "tcp registry.example.com:5000"), "add-destination", "typed")
        try await shootSheet(AddDestinationSheet(model: model, text: "example.com:99999"), "add-destination", "refused")
        try await shootSheet(AddDestinationSheet(model: model, text: "example.com"), "add-destination", "allowed")
    }

    // A name other machines use with the other kind says so.
    @Test func newNetwork() async throws {
        let web = try await supervisor.createMachine(
            MachineRequest(
                name: "fedora", image: "debian-13", cpuCount: 2, memorySize: 2 * Self.gib, diskSize: 32 * Self.gib))
        _ = try await supervisor.change(.network(.hostOnly(name: "lab")), of: web.name)
        let model = try await model(try await debian(), pane: .network)
        try await shootSheet(NewNetworkSheet(model: model, mode: .shared), "new-network", "empty")
        try await shootSheet(NewNetworkSheet(model: model, mode: .shared, text: "lab"), "new-network", "taken")
    }

    // SwiftUI's alert on the Mac is an NSAlert: one with the same words draws as the question does.
    @Test func restartQuestion() async throws {
        let machine = try await debian()
        try await run(machine)
        let model = try await model(machine, pane: .network)
        let words = ConfirmationWords.networkRestart(machine: model.name)
        try await shootAlert(
            (words.title, words.message, [words.action, words.alternative ?? "", "Cancel"]),
            surface: "restart-question",
            state: "running")
    }

    // The question a lower keep asks, whose answer sends only the keep.
    @Test func keepQuestion() async throws {
        let machine = try await debian()
        try await history(of: machine)
        let model = try await model(machine, pane: .snapshots)
        await model.setKeep(1)
        let confirmation = try #require(model.keepConfirmation)
        try await shootAlert(
            (
                MachineSettingsWords.keepQuestion(confirmation.keep),
                MachineSettingsWords.keepConsequence(deletes: confirmation.deletes, of: model.name),
                ["Delete Snapshots", "Cancel"]
            ), surface: "keep-question", state: "lower")
    }

    // A running machine whose run limits its network shows the presets and the rules, and
    // recordings that could not be read say so.
    @Test func runningStates() async throws {
        let machine = try await debian()
        try await run(machine)
        control.egressRun = EgressStatus(
            policy: machine.egress ?? .open, path: .filtered, run: .filtered, pathFollowsPolicy: true)
        let network = try await model(machine, pane: .network)
        network.ruleSelection = [try EgressRule("example.com")]
        try await shoot(network, "machine-settings-network", "running-allowlist")
        recordings.failListing("The recordings folder can’t be read.")
        let agents = try await model(machine, pane: .agents)
        await agents.refreshRecordings()
        try await shoot(agents, "machine-settings-agents", "recordings-unreadable")
        recordings.failListing(nil)
    }

    func shootAlert(
        _ words: (title: String, message: String, buttons: [String]), surface: String, state: String
    ) async throws {
        var size = CGSize.zero
        let view: @MainActor () -> NSView = {
            let alert = NSAlert()
            alert.messageText = words.title
            alert.informativeText = words.message
            for button in words.buttons {
                alert.addButton(withTitle: button)
            }
            alert.layout()
            let content = alert.window.contentView ?? NSView()
            size = content.frame.size
            content.removeFromSuperview()
            return content
        }
        _ = view()
        let shots = try await screenshots.shoot(view, surface: surface, state: state, size: size)
        try expectDrawn(shots)
    }

    private func expectDrawn(_ shots: [Screenshots.Shot]) throws {
        try #require(shots.count == Screenshots.Appearance.allCases.count)
        for shot in shots {
            #expect(!shot.windowWasShown, "\(shot.name)")
            #expect(shot.png.count > 1_000, "\(shot.name)")
            #expect(shot.file == nil || screenshots.folder != nil)
        }
    }
}
