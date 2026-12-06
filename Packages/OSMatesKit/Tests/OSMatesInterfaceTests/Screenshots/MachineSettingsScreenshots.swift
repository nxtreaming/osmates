import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

// The Hardware, Storage, Display, Sound, Power and USB panes alone, stopped and running.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct MachineSettingsScreenshots {
    let screenshots = Screenshots()
    let fixtures = MachineSettingsFixtures()

    func shoot(_ model: MachineSettingsModel, _ pane: MachineSettingsPane, _ state: String) async throws {
        try await MachineSettingsFixtures.shoot(
            MachineSettingsFixtures.pane(pane, of: model), pane, state, in: screenshots)
    }

    // Each pane of a stopped machine, then of the machine running.
    func panes(_ machine: MachineConfiguration, _ panes: [MachineSettingsPane]) async throws {
        for pane in panes {
            try await shoot(try await fixtures.model(machine), pane, "stopped")
        }
        try await fixtures.run(machine)
        for pane in panes {
            try await shoot(try await fixtures.model(machine), pane, "running")
        }
    }

    // Name and Host Name: a Linux machine shut down, a running Windows one whose Edit… waits, a macOS one, and the host
    // name's sheet (ADR-0235).
    @Test func generalPane() async throws {
        let linux = try await fixtures.debian("Build Server")
        try await shoot(try await fixtures.model(linux), .general, "linux-stopped")
        let windows = try await fixtures.windows("Windows 11")
        try await fixtures.run(windows)
        try await shoot(try await fixtures.model(windows), .general, "windows-running")
        let mac = try await fixtures.debian("macOS") { $0.operatingSystem = .macOS }
        try await shoot(try await fixtures.model(mac), .general, "macos-stopped")
        try await MachineSettingsFixtures.shoot(
            HostNameSheet(model: try await fixtures.model(linux)), .general, "host-name-sheet", in: screenshots)
    }

    @Test func linuxPanes() async throws {
        try await panes(try await fixtures.debian(), [.hardware, .storage, .power])
    }

    // A Free Mac's Power pane: keep-awake and Start at Login as in every edition, and the watchdog off and disabled,
    // with the footer that says it needs Pro (ADR-0164, ADR-0238).
    @Test func powerInFree() async throws {
        let account = AccountModel(source: FakeEditionSource(.free(.account)))
        await account.refresh()
        let model = try await fixtures.model(try await fixtures.debian())
        try await MachineSettingsFixtures.shoot(
            MachineSettingsFixtures.pane(.power, of: model).environment(account), .power, "free", in: screenshots)
    }

    // A managed Mac's Sharing and Network panes: the clipboard and shares dimmed, Open not offered, each with the
    // organization's footer (ADR-0195).
    @Test func sharingAndNetworkManaged() async throws {
        let policy = ManagedPolicyModel(
            source: FakeManagedPolicySource(ManagedPolicy(shares: false, clipboard: false, requiredEgress: .allowlist)))
        await policy.refresh()
        let model = try await fixtures.model(try await fixtures.debian())
        for pane in [MachineSettingsPane.sharing, .network] {
            try await MachineSettingsFixtures.shoot(
                MachineSettingsFixtures.pane(pane, of: model).environment(policy), pane, "managed", in: screenshots)
        }
    }

    // A shut-down machine's remembered device, then the devices given to OSMates as the running machine sees them: one
    // attached, one to attach, a camera with its warning and a network adapter its limited network refuses (ADR-0191).
    @Test func usbPane() async throws {
        let away = USBDeviceKey(vendorID: 0x1050, productID: 0x0407, name: "YubiKey OTP+FIDO+CCID")
        let machine = try await fixtures.debian { $0.usbDevices = [away] }
        try await shoot(try await fixtures.model(machine), .usb, "stopped")
        let drive = FakeUSBDevices.flashDrive()
        fixtures.control.usb = FakeMachineControl.USBWorker(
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
        try await fixtures.run(machine)
        try await shoot(try await fixtures.model(machine), .usb, "running")
        fixtures.control.usb = FakeMachineControl.USBWorker(
            listing: USBDeviceListing(machine: machine.name, availability: .ready))
        try await shoot(try await fixtures.model(machine), .usb, "none-given")
    }

    // Hardware has the engine's Processor Name.
    @Test func windowsPanes() async throws {
        try await panes(try await fixtures.windows(), [.hardware, .display, .sound])
    }

    // Camera on, HDR on and two displays, with the security key in Devices.
    @Test func linuxOnTheEngine() async throws {
        let model = try await fixtures.model(try await fixtures.linuxOnTheEngine())
        for pane in [MachineSettingsPane.hardware, .display, .sound, .devices] {
            try await shoot(model, pane, "engine")
        }
    }

    // ADR-0221: on a Mac before macOS 27, 3D and Secure Boot say why under their switches, off and on.
    @Test func linuxBeforeMacOS27() async throws {
        let floor = MachineSettingsFixtures(host: .fakeOnTheFloor)
        let off = try await floor.model(try await floor.debian())
        let on = try await floor.model(
            try await floor.debian("made-on-27") { machine in
                machine.acceleratedGraphics = true
                machine.secureBoot = true
            })
        for (model, state) in [(off, "before-macos-27-off"), (on, "before-macos-27-on")] {
            #expect(model.acceleratedGraphicsNeedsMacOS != nil && model.secureBootNeedsMacOS != nil)
            try await shoot(model, .display, state)
            try await shoot(model, .hardware, state)
        }
        // A desktop made on Apple Virtualization on a Mac on 27 hears where desktops have 3D (ADR-0223).
        let desktop = try await floor.model(
            try await floor.debian("desktop-made-on-27") { machine in
                machine.source = ImageSource(image: "debian-13-desktop")
                machine.display = DisplaySpec(width: 1280, height: 800)
                machine.acceleratedGraphics = true
            })
        #expect(desktop.isLinuxDesktop && desktop.acceleratedGraphicsNeedsMacOS == .on)
        try await shoot(desktop, .display, "before-macos-27-desktop")
        try await shoot(desktop, .hardware, "before-macos-27-desktop")
    }

    // Displays where the machine shows more than one, and where it shows one, with why: macOS, Linux on Apple
    // Virtualization without 3D and on a Mac before macOS 27, Windows and FreeBSD (ADR-0226).
    @Test func displayCounts() async throws {
        let with3D = try await fixtures.debian("v1") { machine in
            machine.acceleratedGraphics = true
            machine.displayCount = 3
        }
        let without3D = try await fixtures.debian("v2") { $0.displayCount = 3 }
        let mac = try await fixtures.debian("mac") { machine in
            machine.operatingSystem = .macOS
            machine.display = DisplaySpec(width: 2880, height: 1800, scale: 2)
        }
        let freeBSD = try await fixtures.debian("freebsd") { machine in
            machine.operatingSystem = .freeBSD
            machine.processor = .standard
            machine.display = DisplaySpec(width: 1280, height: 800)
        }
        let windows = try await fixtures.windows()
        let floor = MachineSettingsFixtures(host: .fakeOnTheFloor)
        let older = try await floor.model(try await floor.debian("w1") { $0.acceleratedGraphics = true })
        let rows: [(MachineSettingsModel, OneDisplayReason?, String)] = [
            (try await fixtures.model(with3D), nil, "apple-virtualization-3d"),
            (try await fixtures.model(without3D), .linuxWithout3D, "apple-virtualization-without-3d"),
            (older, .linux3DNeedsMacOS, "apple-virtualization-before-macos-27"),
            (try await fixtures.model(mac), .macOS, "macos"),
            (try await fixtures.model(windows), .windows, "windows-one-display"),
            (try await fixtures.model(freeBSD), .freeBSD, "freebsd"),
        ]
        for (model, reason, state) in rows {
            #expect(model.oneDisplayReason == reason && model.offersDisplayCount == (reason == nil), "\(state)")
            try await shoot(model, .display, state)
        }
    }

    @Test func displayAndHardwareStates() async throws {
        let windows = try await fixtures.windows()
        try await fixtures.run(windows)
        let display = try await fixtures.model(windows)
        fixtures.control.displayOutcomes = [.pending(reason: .noAgent)]
        await display.setDisplay(width: 2880, height: 1800, scale: 2)
        try await shoot(display, .display, "resize-pending")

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

        let debian = try await fixtures.debian()
        await fixtures.suspend(debian)
        try await shoot(try await fixtures.model(debian), .hardware, "suspended")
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
