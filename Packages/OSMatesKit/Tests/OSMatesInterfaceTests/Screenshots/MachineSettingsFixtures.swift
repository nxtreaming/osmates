import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

// Machines of every kind Machine Settings draws, over the real supervisor with fakes: the index test, the search and
// navigation tests and the screenshot suites share them (ADR-0219).
@MainActor
final class MachineSettingsFixtures {
    // A machine's model in one state, with what its window would have around it.
    struct State {
        let name: String
        let model: MachineSettingsModel
        var environment: (AnyView) -> AnyView = { $0 }
    }

    static let gib: UInt64 = 1 << 30
    static let screen = MachineSettingsHost.Screen(width: 1512, height: 982, visibleWidth: 1512, visibleHeight: 945)
    static let host = MachineSettingsHost(screen: screen)
    static let agent = AgentClient(key: "team:EXAMPLE123", kind: .team, name: "Build Agent", organization: "Example")

    let store = FakeMachineStore()
    let control = FakeMachineControl(display: DisplaySpec(width: 2560, height: 1600, scale: 2))
    let recordings = FakeRecordingStore()
    let supervisor: VirtualMachineSupervisor
    let service: TracedService
    let jobs: JobQueue
    let registration: ServiceRegistration

    init(host: HostCapacity = .fake, loginJob: LaunchAgentStatus = .enabled) {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(),
            library: .fake(store: store, host: host, defaultUser: "alex", macName: "studio"),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            credentials: CredentialLibrary(store: FakeCredentialStore()))
        service = TracedService(supervisor)
        jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
        registration = ServiceRegistration(
            control: FakeLaunchAgentControl(status: .enabled), loginJob: FakeLaunchAgentControl(status: loginJob),
            remoteHelper: FakeLaunchAgentControl(), isOnReadOnlyVolume: false, build: "build-1", openLoginItems: {},
            whenRegistered: {})
    }

    // Linux on Apple Virtualization, with a display.
    func debian(
        _ name: String = "debian", _ change: (inout MachineConfiguration) throws -> Void = { _ in }
    ) async throws -> MachineConfiguration {
        var machine = try await supervisor.createMachine(
            MachineRequest(
                name: name, image: "debian-13", cpuCount: 4, memorySize: 4 * Self.gib, diskSize: 64 * Self.gib))
        machine.display = DisplaySpec(width: 1920, height: 1200)
        try change(&machine)
        try await store.update(machine)
        await store.setDiskUsage(DiskUsage(size: 64 * Self.gib, allocated: 9 * Self.gib), of: machine.id)
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 212 * Self.gib, free: 212 * Self.gib))
        return machine
    }

    // On the engine, at 200%, with sound.
    func windows(
        _ name: String = "windows", _ change: (inout MachineConfiguration) throws -> Void = { _ in }
    ) async throws -> MachineConfiguration {
        try await debian(name) { machine in
            machine.operatingSystem = .windows
            machine.processor = .standard
            machine.memorySize = 8 * Self.gib
            machine.display = DisplaySpec(width: 2560, height: 1600, scale: 2)
            machine.sound = SoundSettings(muted: false, microphone: false)
            try change(&machine)
        }
    }

    // On the engine, with its camera on, HDR on and two displays.
    func linuxOnTheEngine(_ name: String = "fedora") async throws -> MachineConfiguration {
        try await debian(name) { machine in
            machine.chosenEngine = .hypervisor
            machine.processor = .standard
            machine.secureBoot = nil
            machine.sound = SoundSettings(muted: false, microphone: false)
            machine.camera = CameraSettings(on: true)
            machine.highDynamicRange = true
            machine.displayCount = 2
        }
    }

    // On a shared network, its access limited to a preset and two destinations, with a forward and two shares, one
    // read-only.
    func networked(_ name: String = "debian") async throws -> MachineConfiguration {
        try await debian(name) { machine in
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
        }
    }

    func run(_ machine: some ConfigurableMachine) async throws {
        control.reportedSoundStatus = machine.sound.map { SoundStatus(settings: $0) }
        control.forwardStatuses = (machine.forwards ?? []).map {
            ForwardStatus(forward: $0, state: .listening, connections: 1)
        }
        control.reportedShares = machine.shares.map { ShareStatus(share: $0) }
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
    }

    func suspend(_ machine: some ConfiguredMachine) async {
        await store.suspend(
            machine.id,
            Suspension(savedAt: .now, hostBuild: nil, bytes: 4 * Self.gib, flushed: true, networkPath: .direct))
    }

    // Snapshots the policy counts.
    func history(of machine: MachineConfiguration) async throws {
        for _ in 0..<3 {
            let snapshot = try await supervisor.takeSnapshot(
                of: machine, origin: .schedule(.hourly), includingMemory: false)
            await store.setReclaimable(2 * Self.gib, of: snapshot.id)
        }
    }

    // gh, granted to the machine, whose access allows GitHub.
    func grantGitHub(to machine: some ConfiguredMachine) async throws {
        _ = try await supervisor.addCredential(
            CredentialRequest(
                name: "gh",
                uses: [
                    CredentialUse(
                        host: CredentialHost(name: "api.github.com"),
                        place: .header(field: "Authorization", prefix: "Bearer ")),
                    CredentialUse(host: CredentialHost(name: "github.com"), place: .basic),
                ], variable: "GH_TOKEN"), value: Data("ghp_4f2a9c0e1b7d58aa".utf8))
        _ = try await supervisor.grantCredential(CredentialGrantRequest(credential: "gh", machine: machine.name))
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

    func model(_ machine: some ConfiguredMachine) async throws -> MachineSettingsModel {
        let model = MachineSettingsModel(
            machine: machine.id, service: service, jobs: jobs, recordings: RecordingReader(store: recordings),
            access: access(to: machine), credentials: supervisor, registration: registration)
        guard await model.load() else { throw FixtureError.notLoaded(machine.name) }
        await model.agents?.load()
        await model.credentials?.load()
        return model
    }

    enum FixtureError: Error {
        case notLoaded(String)
    }

    // A pane alone, at its 560 points and as tall as its form, as Settings' panes draw; the window is
    // MachineSettingsWindowScreenshots'.
    static func shoot(
        _ view: some View, _ pane: MachineSettingsPane, _ state: String, in screenshots: Screenshots
    ) async throws {
        let width = SettingsWindowSize.pane
        let height = NSHostingView(rootView: view.frame(width: width)).fittingSize.height
        let shots = try await screenshots.shoot(
            view, surface: "machine-settings-\(pane.rawValue)", state: state,
            size: CGSize(width: width, height: max(height, 200)))
        try #require(shots.count == Screenshots.Appearance.allCases.count)
        for shot in shots {
            #expect(!shot.windowWasShown, "\(shot.name)")
            #expect(shot.png.count > 1_000, "\(shot.name)")
            #expect(shot.file == nil || screenshots.folder != nil)
        }
    }

    static func pane(_ pane: MachineSettingsPane, of model: MachineSettingsModel) -> some View {
        MachineSettingsPaneView(pane: pane, model: model, host: host)
    }

    // Every kind of machine and every state that changes what the panes show.
    static func states() async throws -> [State] {
        var states: [State] = []
        let fixtures = MachineSettingsFixtures()

        let debian = try await fixtures.debian()
        states.append(State(name: "linux stopped", model: try await fixtures.model(debian)))
        let account = AccountModel(source: FakeEditionSource(.free(.account)))
        await account.refresh()
        states.append(
            State(name: "linux in Free", model: try await fixtures.model(debian)) { AnyView($0.environment(account)) })
        let policy = ManagedPolicyModel(
            source: FakeManagedPolicySource(ManagedPolicy(shares: false, clipboard: false, requiredEgress: .allowlist)))
        await policy.refresh()
        states.append(
            State(name: "linux on a managed Mac", model: try await fixtures.model(debian)) {
                AnyView($0.environment(policy))
            })

        let suspended = try await fixtures.debian("suspended")
        await fixtures.suspend(suspended)
        states.append(State(name: "linux suspended", model: try await fixtures.model(suspended)))

        let sound = try await fixtures.debian("desk") { $0.sound = .standard }
        states.append(State(name: "linux with sound", model: try await fixtures.model(sound)))

        let headless = try await fixtures.debian("server") { $0.display = nil }
        states.append(State(name: "linux without a display", model: try await fixtures.model(headless)))

        let networked = try await fixtures.networked("lab")
        try await fixtures.history(of: networked)
        states.append(State(name: "linux allowlist stopped", model: try await fixtures.model(networked)))

        let engine = try await fixtures.linuxOnTheEngine()
        states.append(State(name: "linux on the engine stopped", model: try await fixtures.model(engine)))

        let windows = try await fixtures.windows {
            $0.egress = EgressPolicy(
                mode: .allowlist, rules: [try EgressRule(transport: nil, destination: .preset(.github))])
        }
        try await fixtures.grantGitHub(to: windows)
        states.append(State(name: "windows stopped", model: try await fixtures.model(windows)))

        let mac = try await fixtures.debian("mac") { machine in
            machine.operatingSystem = .macOS
            machine.clipboard = .both
            machine.display = DisplaySpec(width: 2880, height: 1800, scale: 2)
        }
        states.append(State(name: "macOS", model: try await fixtures.model(mac)))

        let freeBSD = try await fixtures.debian("freebsd") { machine in
            machine.operatingSystem = .freeBSD
            machine.processor = .standard
            machine.display = DisplaySpec(width: 1280, height: 800)
        }
        states.append(State(name: "FreeBSD", model: try await fixtures.model(freeBSD)))

        let temporary = try await fixtures.windows("temporary") { $0.isEphemeral = true }
        states.append(State(name: "temporary windows", model: try await fixtures.model(temporary)))
        let template = try await fixtures.windows("template") { $0.templateSince = .now }
        states.append(State(name: "windows template", model: try await fixtures.model(template)))
        let sandbox = try await fixtures.supervisor.cloneMachine(
            CloneRequest(source: windows.name, name: "sandbox", preset: .agentSandbox))
        states.append(State(name: "agent sandbox", model: try await fixtures.model(sandbox)))

        // Running last, each with the worker's answers: shares, forwards, sound, USB.
        try await fixtures.run(debian)
        states.append(State(name: "linux running", model: try await fixtures.model(debian)))
        try await fixtures.run(networked)
        states.append(State(name: "linux allowlist running", model: try await fixtures.model(networked)))
        try await fixtures.run(engine)
        states.append(State(name: "linux on the engine running", model: try await fixtures.model(engine)))
        try await fixtures.run(windows)
        states.append(State(name: "windows running", model: try await fixtures.model(windows)))

        let usb = try await fixtures.debian("usb") {
            $0.usbDevices = [USBDeviceKey(vendorID: 0x1050, productID: 0x0407, name: "YubiKey OTP+FIDO+CCID")]
        }
        let drive = FakeUSBDevices.flashDrive()
        fixtures.control.usb = FakeMachineControl.USBWorker(
            listing: USBDeviceListing(
                machine: usb.name, availability: .ready,
                devices: [
                    USBDeviceEntry(device: drive, attached: true, remembered: true),
                    USBDeviceEntry(device: FakeUSBDevices.webcam()),
                ],
                remembered: [
                    USBRememberedDevice(key: drive.key, present: true),
                    USBRememberedDevice(
                        key: USBDeviceKey(vendorID: 0x1050, productID: 0x0407, name: "YubiKey OTP+FIDO+CCID"),
                        present: false),
                ]))
        try await fixtures.run(usb)
        states.append(State(name: "USB devices", model: try await fixtures.model(usb)))

        for (name, gives, on) in [("nested offered", true, false), ("nested where the Mac lacks it", false, true)] {
            let host = HostCapacity(
                processorCount: 10, memorySize: 32 << 30,
                virtualization: EngineLimits(
                    cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30), nestedVirtualization: gives),
                engineNestedVirtualization: gives)
            let nested = MachineSettingsFixtures(host: host)
            let machine = try await nested.windows { $0.nestedVirtualization = on }
            states.append(State(name: name, model: try await nested.model(machine)))
        }

        // A Mac before macOS 27: Apple Virtualization's 3D and Secure Boot off, and on as a Mac on 27 made them
        // (ADR-0221).
        let floor = MachineSettingsFixtures(host: .fakeOnTheFloor)
        let madeHere = try await floor.debian("made-here")
        states.append(State(name: "linux before macOS 27", model: try await floor.model(madeHere)))
        let madeOn27 = try await floor.debian("made-on-27") { machine in
            machine.acceleratedGraphics = true
            machine.secureBoot = true
        }
        states.append(State(name: "linux before macOS 27 with both on", model: try await floor.model(madeOn27)))

        let loginItem = MachineSettingsFixtures(loginJob: .notRegistered)
        let starts = try await loginItem.debian { $0.startsAtLogin = true }
        states.append(State(name: "login item missing", model: try await loginItem.model(starts)))
        return states
    }
}
