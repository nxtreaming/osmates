import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

// Each pane stopped and running, at the window's default and smallest sizes.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct MachineSettingsScreenshots {
    let screenshots = Screenshots()
    let store = FakeMachineStore()
    let control = FakeMachineControl(display: DisplaySpec(width: 2560, height: 1600, scale: 2))
    let supervisor: VirtualMachineSupervisor
    let service: TracedService
    let jobs: JobQueue
    let memory = MachineSettingsMemory(suite: "com.osmates.tests.screenshots.\(UUID().uuidString)")
    static let ideal = CGSize(width: 760, height: 520)
    static let smallest = CGSize(width: 640, height: 440)
    static let gib: UInt64 = 1 << 30

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(),
            library: .fake(store: store, defaultUser: "alex", macName: "studio"), hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        service = TracedService(supervisor)
        jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
    }

    func debian() async throws -> MachineConfiguration {
        var machine = try await supervisor.createMachine(
            MachineRequest(
                name: "debian", image: "debian-13", cpuCount: 4, memorySize: 4 * Self.gib, diskSize: 64 * Self.gib))
        machine.display = DisplaySpec(width: 1920, height: 1200)
        try await store.update(machine)
        await store.setDiskUsage(DiskUsage(size: 64 * Self.gib, allocated: 9 * Self.gib), of: machine.id)
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 212 * Self.gib, free: 212 * Self.gib))
        return machine
    }

    // On the engine, at 200%, with sound.
    func windows() async throws -> MachineConfiguration {
        var machine = try await supervisor.createMachine(
            MachineRequest(
                name: "windows", image: "debian-13", cpuCount: 4, memorySize: 8 * Self.gib, diskSize: 64 * Self.gib))
        machine.operatingSystem = .windows
        machine.processor = .standard
        machine.display = DisplaySpec(width: 2560, height: 1600, scale: 2)
        machine.sound = SoundSettings(muted: false, microphone: false)
        try await store.update(machine)
        return machine
    }

    func run(_ machine: some ConfigurableMachine) async throws {
        control.reportedSoundStatus = machine.sound.map { SoundStatus(settings: $0) }
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
    }

    func model(_ machine: some ConfiguredMachine, pane: MachineSettingsPane) async throws -> MachineSettingsModel {
        let registration = ServiceRegistration(
            control: FakeLaunchAgentControl(status: .enabled), loginJob: FakeLaunchAgentControl(status: .enabled),
            remoteHelper: FakeLaunchAgentControl(), isOnReadOnlyVolume: false, build: "build-1", openLoginItems: {},
            whenRegistered: {})
        let model = MachineSettingsModel(
            machine: machine.id, service: service, jobs: jobs, memory: memory, requestedPane: pane,
            registration: registration)
        #expect(await model.load())
        return model
    }

    static let host = MachineSettingsHost(
        screen: MachineSettingsHost.Screen(width: 1512, height: 982, visibleWidth: 1512, visibleHeight: 945))

    func window(_ model: MachineSettingsModel?) -> some View {
        MachineSettingsView(model: model, host: Self.host)
    }

    func shoot(_ model: MachineSettingsModel?, _ surface: String, _ state: String) async throws {
        let view = window(model)
        try expectDrawn(await screenshots.shoot(view, surface: surface, state: state, size: Self.ideal))
        try expectDrawn(await screenshots.shoot(view, surface: surface, state: state, size: Self.smallest, small: true))
    }

    // Each pane of a stopped machine, then of the machine running.
    func panes(_ machine: MachineConfiguration, _ panes: [MachineSettingsPane]) async throws {
        for pane in panes {
            try await shoot(try await model(machine, pane: pane), "machine-settings-\(pane.rawValue)", "stopped")
        }
        try await run(machine)
        for pane in panes {
            try await shoot(try await model(machine, pane: pane), "machine-settings-\(pane.rawValue)", "running")
        }
    }

    @Test func linuxPanes() async throws {
        try await panes(try await debian(), [.hardware, .storage, .power])
    }

    // A Free Mac's Power pane: each toggle off and disabled, with the footer that says it needs Pro (ADR-0164).
    @Test func powerInFree() async throws {
        let account = AccountModel(source: FakeEditionSource(.free(.account)))
        await account.refresh()
        let view = window(try await model(try await debian(), pane: .power)).environment(account)
        for (size, small) in [(Self.ideal, false), (Self.smallest, true)] {
            try expectDrawn(
                await screenshots.shoot(
                    view, surface: "machine-settings-power", state: "free", size: size, small: small))
        }
    }

    // A managed Mac's Sharing and Network panes: the clipboard and shares dimmed, Open not offered, each with the
    // organization's footer (ADR-0195).
    @Test func sharingAndNetworkManaged() async throws {
        let policy = ManagedPolicyModel(
            source: FakeManagedPolicySource(ManagedPolicy(shares: false, clipboard: false, requiredEgress: .allowlist)))
        await policy.refresh()
        let machine = try await debian()
        for pane in [MachineSettingsPane.sharing, .network] {
            let view = window(try await model(machine, pane: pane)).environment(policy)
            for (size, small) in [(Self.ideal, false), (Self.smallest, true)] {
                try expectDrawn(
                    await screenshots.shoot(
                        view, surface: "machine-settings-\(pane.rawValue)", state: "managed", size: size, small: small))
            }
        }
    }

    // A shut-down machine's remembered device, then the devices given to OSMates as the running machine sees them: one
    // attached, one to attach, a camera with its warning and a network adapter its limited network refuses (ADR-0191).
    @Test func usbPane() async throws {
        var machine = try await debian()
        let away = USBDeviceKey(vendorID: 0x1050, productID: 0x0407, name: "YubiKey OTP+FIDO+CCID")
        machine.usbDevices = [away]
        try await store.update(machine)
        try await shoot(try await model(machine, pane: .usb), "machine-settings-usb", "stopped")
        let drive = FakeUSBDevices.flashDrive()
        control.usb = FakeMachineControl.USBWorker(
            listing: USBDeviceListing(
                machine: machine.name, availability: .ready,
                devices: [
                    USBDeviceEntry(device: drive, attached: true, remembered: true),
                    USBDeviceEntry(device: FakeUSBDevices.securityKey()),
                    USBDeviceEntry(device: FakeUSBDevices.webcam()),
                    USBDeviceEntry(
                        device: FakeUSBDevices.ethernetAdapter(),
                        refusal: .networkClass(.vendorSpecific, sandbox: false)),
                ],
                remembered: [
                    USBRememberedDevice(key: drive.key, present: true), USBRememberedDevice(key: away, present: false),
                ]))
        try await run(machine)
        try await shoot(try await model(machine, pane: .usb), "machine-settings-usb", "running")
        control.usb = FakeMachineControl.USBWorker(
            listing: USBDeviceListing(machine: machine.name, availability: .ready))
        try await shoot(try await model(machine, pane: .usb), "machine-settings-usb", "none-given")
    }

    // Hardware has the engine's Processor Name.
    @Test func windowsPanes() async throws {
        try await panes(try await windows(), [.hardware, .display, .sound])
    }

    @Test func linuxOnTheEngine() async throws {
        var machine = try await debian()
        machine.chosenEngine = .hypervisor
        machine.processor = .standard
        machine.secureBoot = nil
        machine.sound = SoundSettings(muted: false, microphone: false)
        try await store.update(machine)
        for pane in [MachineSettingsPane.hardware, .sound] {
            try await shoot(try await model(machine, pane: pane), "machine-settings-\(pane.rawValue)", "engine")
        }
    }

    // osmatesd went away after the window loaded.
    @Test func unreachable() async throws {
        let model = try await model(try await debian(), pane: .hardware)
        service.statusScript = .fails(.serviceUnreachable("The connection to OSMates' background service was lost."))
        #expect(await !model.load())
        try await shoot(model, "machine-settings", "unreachable")
    }

    @Test func beforeTheLoad() async throws {
        try await shoot(nil, "machine-settings", "loading")
        let machine = try await debian()
        service.statusScript = .fails(.serviceUnreachable("The connection to OSMates' background service was lost."))
        let model = MachineSettingsModel(machine: machine.id, service: service, jobs: jobs, memory: memory)
        #expect(await !model.load())
        try await shoot(model, "machine-settings", "unavailable")
    }

    @Test func displayAndHardwareStates() async throws {
        let windows = try await windows()
        try await run(windows)
        let display = try await model(windows, pane: .display)
        control.displayOutcomes = [.pending(reason: .noAgent)]
        await display.setDisplay(width: 2880, height: 1800, scale: 2)
        try await shoot(display, "machine-settings-display", "resize-pending")

        var headless = try await supervisor.createMachine(
            MachineRequest(
                name: "fedora", image: "debian-13", cpuCount: 2, memorySize: 2 * Self.gib, diskSize: 32 * Self.gib))
        headless.display = nil
        try await store.update(headless)
        try await shoot(try await model(headless, pane: .display), "machine-settings-display", "headless")

        // Custom…'s sheet: the machine's size, then one it does not take.
        var custom = try #require(display.customDisplaySize)
        let sheet = CGSize(width: 400, height: 260)
        try expectDrawn(
            await screenshots.shoot(
                CustomDisplaySheet(model: display, size: custom), surface: "machine-settings-custom-size",
                state: "default", size: sheet))
        custom.width = "2561"
        try expectDrawn(
            await screenshots.shoot(
                CustomDisplaySheet(model: display, size: custom), surface: "machine-settings-custom-size",
                state: "refused", size: sheet))

        let debian = try await debian()
        await store.suspend(
            debian.id,
            Suspension(savedAt: .now, hostBuild: nil, bytes: 4 * Self.gib, flushed: true, networkPath: .direct))
        try await shoot(try await model(debian, pane: .hardware), "machine-settings-hardware", "suspended")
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
