import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// osmatesd asks a running machine's worker, and records what the machine remembers in its config.json; a shut-down
// machine lists and forgets what it remembers (ADR-0191).
extension VirtualMachineSupervisorTests {
    static func given(_ machine: String, _ devices: [HostUSBDevice] = [FakeUSBDevices.flashDrive()]) -> USBDeviceListing
    {
        USBDeviceListing(machine: machine, availability: .ready, devices: devices.map { USBDeviceEntry(device: $0) })
    }

    static let driveKey = USBDeviceKey(vendorID: 0x0781, productID: 0x5581, serial: "4C530001", name: "Ultra")

    func usbEvents(of machine: MachineConfiguration, in supervisor: VirtualMachineSupervisor) async throws -> Int {
        try await supervisor.events(after: nil, of: machine.id.description, waiting: .zero).filter {
            $0.kind == .settingsChanged
        }.count
    }

    @Test func aShutDownMachineListsWhatItRemembers() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await library.rememberUSB([Self.driveKey], for: machine)

        let listing = try await supervisor.usbDevices(of: machine.name)

        #expect(listing.availability == .notRunning)
        #expect(listing.devices.isEmpty)
        #expect(listing.remembered == [USBRememberedDevice(key: Self.driveKey, present: false)])
        #expect(!listing.pointsToAccessoriesMenu)
    }

    @Test func aShutDownMachineTakesNoDevice() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)

        await #expect(throws: ServiceError.usbNotNow(machine: machine.name, .notRunning)) {
            _ = try await supervisor.attachUSB(USBDeviceSelector("0781:5581"), to: machine.name)
        }
        let words = Explanation(ServiceError.usbNotNow(machine: machine.name, .notRunning))
        #expect(words.actions == [.start(machine: machine.name, withoutNetwork: false, queue: false)])
    }

    // ADR-0221: a Mac before macOS 27 lists what a machine remembers and takes no device, whatever the machine's state.
    @Test func aMacBeforeMacOS27KeepsWhatAMachineRemembersAndTakesNoDevice() async throws {
        let older = MachineLibrary.fake(
            store: store, images: images, secrets: secrets, host: .fakeOnTheFloor, bundleLock: bundleLock,
            exporter: exporter)
        let supervisor = makeSupervisor(library: older)
        let machine = try await libraryMachine(supervisor)
        try await older.rememberUSB([Self.driveKey], for: machine)
        let needs = USBAvailability.needsMacOS(MacOSVersion(27))

        let listing = try await supervisor.usbDevices(of: machine.name)

        #expect(listing.availability == needs)
        #expect(listing.devices.isEmpty)
        #expect(listing.remembered == [USBRememberedDevice(key: Self.driveKey, present: false)])
        #expect(!listing.pointsToAccessoriesMenu)
        await #expect(throws: ServiceError.usbNotNow(machine: machine.name, needs)) {
            _ = try await supervisor.attachUSB(USBDeviceSelector("0781:5581"), to: machine.name)
        }
        #expect(try await older.machine(named: machine.name).usbDevices == [Self.driveKey])
        #expect(Explanation(ServiceError.usbNotNow(machine: machine.name, needs)).actions.isEmpty)
    }

    @Test func aRunningMachinesAttachIsRecordedInItsConfiguration() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        control.usb = FakeMachineControl.USBWorker(listing: Self.given(machine.name))
        try await run(machine, in: supervisor)
        let before = try await usbEvents(of: machine, in: supervisor)

        let change = try await supervisor.attachUSB(USBDeviceSelector("0781:5581"), to: machine.name)

        #expect(change.key == Self.driveKey && change.remembered)
        #expect(control.usb.attached == [try USBDeviceSelector("0781:5581")])
        #expect(try await library.machine(named: machine.name).usbDevices == [Self.driveKey])
        #expect(try await usbEvents(of: machine, in: supervisor) == before + 1)
        #expect(try await supervisor.usbDevices(of: machine.name).devices.first?.attached == true)
    }

    @Test func aRefusalThatRemembersTheDeviceIsRecordedToo() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        let refusal = ServiceError.usbDeviceRefused(
            machine: machine.name, device: "Ultra", reason: .noController, remembered: true)
        var worker = FakeMachineControl.USBWorker(listing: Self.given(machine.name))
        worker.attachFailure = refusal
        worker.remembersOnFailure = true
        control.usb = worker
        try await run(machine, in: supervisor)

        await #expect(throws: refusal) {
            _ = try await supervisor.attachUSB(USBDeviceSelector("0781:5581"), to: machine.name)
        }
        #expect(try await library.machine(named: machine.name).usbDevices == [Self.driveKey])
        #expect(Explanation(refusal).actions == [.shutDown(machine: machine.name)])
    }

    @Test func aRunningMachinesDetachForgetsTheDevice() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        control.usb = FakeMachineControl.USBWorker(listing: Self.given(machine.name))
        try await run(machine, in: supervisor)
        _ = try await supervisor.attachUSB(USBDeviceSelector("0781:5581"), to: machine.name)

        _ = try await supervisor.detachUSB(USBDeviceSelector("0781:5581"), from: machine.name)

        #expect(control.usb.detached == [try USBDeviceSelector("0781:5581")])
        #expect(try await library.machine(named: machine.name).usbDevices == nil)
    }

    @Test func aShutDownMachineForgetsARememberedDevice() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        let key = USBDeviceKey(vendorID: 0x1050, productID: 0x0407, name: "YubiKey OTP+FIDO+CCID")
        try await library.rememberUSB([Self.driveKey, key], for: machine)
        let before = try await usbEvents(of: machine, in: supervisor)

        let change = try await supervisor.detachUSB(USBDeviceSelector("1050:0407"), from: machine.name)

        #expect(change.key == key && change.entry == nil && !change.remembered)
        #expect(try await library.machine(named: machine.name).usbDevices == [Self.driveKey])
        #expect(try await usbEvents(of: machine, in: supervisor) == before + 1)
        #expect(control.usb.detached.isEmpty, "no worker runs it")
        await #expect(
            throws: ServiceError.usbDeviceNotRemembered(
                machine: machine.name, device: "1050:0407", remembered: ["Ultra"])
        ) { _ = try await supervisor.detachUSB(USBDeviceSelector("1050:0407"), from: machine.name) }
    }

    @Test func aStartCarriesTheRememberedDevicesAndTheirController() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        try await library.rememberUSB([Self.driveKey], for: machine)

        _ = try await supervisor.startMachine(named: machine.name)
        let assignment = try await supervisor.checkIn(machine.id, worker: 7, control: control)

        #expect(assignment.spec.usbDevices == [Self.driveKey])
        #expect(assignment.spec.hasFrameworkUSBController)
        #expect(assignment.spec.isSandbox == nil)
    }

    @Test func aRememberedListKeepsAtMost32Devices() async throws {
        let supervisor = makeSupervisor()
        let machine = try await libraryMachine(supervisor)
        let keys = (0..<40).map { USBDeviceKey(vendorID: 1, productID: UInt16($0)) }
        try await library.rememberUSB(keys, for: machine)
        #expect(try await library.machine(named: machine.name).usbDevices == Array(keys.suffix(32)))
    }
}
