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
        // Every kind of machine and every state that changes what the panes show.
        enum Kind: String, CaseIterable, Sendable, CustomTestStringConvertible {
            case linuxStopped = "linux stopped"
            case linuxInFree = "linux in Free"
            case linuxOnAManagedMac = "linux on a managed Mac"
            case linuxSuspended = "linux suspended"
            case linuxWithSound = "linux with sound"
            case linuxWithoutADisplay = "linux without a display"
            case linuxAllowlistStopped = "linux allowlist stopped"
            case linuxOnTheEngineStopped = "linux on the engine stopped"
            case windowsStopped = "windows stopped"
            case macOS = "macOS"
            case freeBSD = "FreeBSD"
            case temporaryWindows = "temporary windows"
            case windowsTemplate = "windows template"
            case agentSandbox = "agent sandbox"
            case linuxRunning = "linux running"
            case linuxAllowlistRunning = "linux allowlist running"
            case linuxOnTheEngineRunning = "linux on the engine running"
            case windowsRunning = "windows running"
            case usbDevices = "USB devices"
            case nestedOffered = "nested offered"
            case nestedWhereTheMacLacksIt = "nested where the Mac lacks it"
            case linuxBeforeMacOS27 = "linux before macOS 27"
            case linuxBeforeMacOS27WithBothOn = "linux before macOS 27 with both on"
            case loginItemMissing = "login item missing"

            var testDescription: String { rawValue }
        }

        let kind: Kind
        let model: MachineSettingsModel
        var environment: (AnyView) -> AnyView = { $0 }

        var name: String { kind.rawValue }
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

    // One state, its machine alone in a library of its own.
    static func state(_ kind: State.Kind) async throws -> State {
        let fixtures = MachineSettingsFixtures(
            host: host(for: kind), loginJob: kind == .loginItemMissing ? .notRegistered : .enabled)
        var environment: (AnyView) -> AnyView = { $0 }
        let machine: any ConfiguredMachine
        switch kind {
        case .linuxStopped:
            machine = try await fixtures.debian()
        case .linuxInFree:
            let account = AccountModel(source: FakeEditionSource(.free(.account)))
            await account.refresh()
            environment = { AnyView($0.environment(account)) }
            machine = try await fixtures.debian()
        case .linuxOnAManagedMac:
            let policy = ManagedPolicyModel(
                source: FakeManagedPolicySource(
                    ManagedPolicy(shares: false, clipboard: false, requiredEgress: .allowlist)))
            await policy.refresh()
            environment = { AnyView($0.environment(policy)) }
            machine = try await fixtures.debian()
        case .linuxSuspended:
            let suspended = try await fixtures.debian("suspended")
            await fixtures.suspend(suspended)
            machine = suspended
        case .linuxWithSound:
            machine = try await fixtures.debian("desk") { $0.sound = .standard }
        case .linuxWithoutADisplay:
            machine = try await fixtures.debian("server") { $0.display = nil }
        case .linuxAllowlistStopped, .linuxAllowlistRunning:
            let networked = try await fixtures.networked("lab")
            try await fixtures.history(of: networked)
            if kind == .linuxAllowlistRunning {
                try await fixtures.run(networked)
            }
            machine = networked
        case .linuxOnTheEngineStopped, .linuxOnTheEngineRunning:
            let engine = try await fixtures.linuxOnTheEngine()
            if kind == .linuxOnTheEngineRunning {
                try await fixtures.run(engine)
            }
            machine = engine
        case .windowsStopped, .windowsRunning, .agentSandbox:
            let windows = try await fixtures.windows {
                $0.egress = EgressPolicy(
                    mode: .allowlist, rules: [try EgressRule(transport: nil, destination: .preset(.github))])
            }
            try await fixtures.grantGitHub(to: windows)
            switch kind {
            case .windowsRunning:
                try await fixtures.run(windows)
                machine = windows
            case .agentSandbox:
                machine = try await fixtures.supervisor.cloneMachine(
                    CloneRequest(source: windows.name, name: "sandbox", preset: .agentSandbox))
            default:
                machine = windows
            }
        case .macOS:
            machine = try await fixtures.debian("mac") { machine in
                machine.operatingSystem = .macOS
                machine.clipboard = .both
                machine.display = DisplaySpec(width: 2880, height: 1800, scale: 2)
            }
        case .freeBSD:
            machine = try await fixtures.debian("freebsd") { machine in
                machine.operatingSystem = .freeBSD
                machine.processor = .standard
                machine.display = DisplaySpec(width: 1280, height: 800)
            }
        case .temporaryWindows:
            machine = try await fixtures.windows("temporary") { $0.isEphemeral = true }
        case .windowsTemplate:
            machine = try await fixtures.windows("template") { $0.templateSince = .now }
        case .linuxRunning:
            let debian = try await fixtures.debian()
            try await fixtures.run(debian)
            machine = debian
        case .usbDevices:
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
            machine = usb
        case .nestedOffered, .nestedWhereTheMacLacksIt:
            machine = try await fixtures.windows { $0.nestedVirtualization = kind == .nestedWhereTheMacLacksIt }
        case .linuxBeforeMacOS27:
            machine = try await fixtures.debian("made-here")
        case .linuxBeforeMacOS27WithBothOn:
            // As a Mac on macOS 27 made it (ADR-0221).
            machine = try await fixtures.debian("made-on-27") { machine in
                machine.acceleratedGraphics = true
                machine.secureBoot = true
            }
        case .loginItemMissing:
            machine = try await fixtures.debian { $0.startsAtLogin = true }
        }
        return State(kind: kind, model: try await fixtures.model(machine), environment: environment)
    }

    // Nested virtualization offered by the Mac or not, and a Mac before macOS 27, where Apple Virtualization's 3D and
    // Secure Boot are off (ADR-0221).
    private static func host(for kind: State.Kind) -> HostCapacity {
        switch kind {
        case .nestedOffered, .nestedWhereTheMacLacksIt:
            let gives = kind == .nestedOffered
            return HostCapacity(
                processorCount: 10, memorySize: 32 << 30,
                virtualization: EngineLimits(
                    cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30), nestedVirtualization: gives),
                engineNestedVirtualization: gives)
        case .linuxBeforeMacOS27, .linuxBeforeMacOS27WithBothOn:
            return .fakeOnTheFloor
        default:
            return .fake
        }
    }
}
