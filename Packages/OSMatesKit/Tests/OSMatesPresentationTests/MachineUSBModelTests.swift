import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// The USB pane's model over the real supervisor with a fake worker (ADR-0191).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct MachineUSBModelTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let control = FakeMachineControl()
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor

    init() {
        library = .fake(store: store)
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)))
    }

    func runningMachine(given devices: [HostUSBDevice]) async throws -> MachineConfiguration {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        control.usb = FakeMachineControl.USBWorker(
            listing: USBDeviceListing(
                machine: "dev", availability: .ready, devices: devices.map { USBDeviceEntry(device: $0) }))
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        return machine
    }

    @Test func pointsToTheMenuWhileNothingIsGiven() async throws {
        let machine = try await runningMachine(given: [])
        let model = MachineUSBModel(machine: machine.id, service: supervisor)
        await model.load()
        #expect(model.pointsToAccessoriesMenu)
        #expect(model.takesDevices)
        #expect(model.devices.isEmpty)
    }

    @Test func attachesAndDetachesADevice() async throws {
        let machine = try await runningMachine(given: [FakeUSBDevices.flashDrive()])
        let model = MachineUSBModel(machine: machine.id, service: supervisor)
        await model.load()
        let drive = try #require(model.devices.first)

        await model.attach(drive)
        #expect(control.usb.attached == [try USBDeviceSelector("0781:5581")])
        #expect(model.devices.first?.attached == true)
        #expect(model.failure == nil)

        await model.detach(try #require(model.devices.first))
        #expect(control.usb.detached == [try USBDeviceSelector("0781:5581")])
        #expect(model.devices.first?.attached == false)
    }

    @Test func asksBeforeAttachingAnIsochronousDevice() async throws {
        let machine = try await runningMachine(given: [FakeUSBDevices.webcam()])
        let model = MachineUSBModel(machine: machine.id, service: supervisor)
        await model.load()
        let webcam = try #require(model.devices.first)

        await model.attach(webcam)
        #expect(model.confirming == webcam)
        #expect(control.usb.attached.isEmpty)

        await model.attach(webcam, confirmed: true)
        #expect(model.confirming == nil)
        #expect(control.usb.attached == [try USBDeviceSelector("046d:082d")])
    }

    @Test func namesOneOfTwoDevicesOfAModelByItsSerial() async throws {
        let machine = try await runningMachine(given: [
            FakeUSBDevices.flashDrive(registryID: 1, serial: "4C530001"),
            FakeUSBDevices.flashDrive(registryID: 2, serial: "4C530002"),
        ])
        let model = MachineUSBModel(machine: machine.id, service: supervisor)
        await model.load()

        await model.attach(try #require(model.devices.last))
        #expect(control.usb.attached == [try USBDeviceSelector("0781:5581", serial: "4C530002")])
    }

    @Test func keepsTheRefusalForThePane() async throws {
        let machine = try await runningMachine(given: [FakeUSBDevices.flashDrive()])
        var worker = control.usb
        worker.attachFailure = .usbDeviceNotAttached(machine: "dev", device: "Ultra", reason: .inUse)
        control.usb = worker
        let model = MachineUSBModel(machine: machine.id, service: supervisor)
        await model.load()

        await model.attach(try #require(model.devices.first))
        #expect(
            model.failure as? ServiceError == .usbDeviceNotAttached(machine: "dev", device: "Ultra", reason: .inUse))
        #expect(model.changing.isEmpty)
    }

    @Test func forgetsARememberedDeviceOfAShutDownMachine() async throws {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let key = USBDeviceKey(vendorID: 0x1050, productID: 0x0407, name: "YubiKey OTP+FIDO+CCID")
        try await library.rememberUSB([key], for: machine)
        let model = MachineUSBModel(machine: machine.id, service: supervisor)
        await model.load()
        #expect(!model.takesDevices)
        #expect(model.away == [USBRememberedDevice(key: key, present: false)])

        await model.forget(try #require(model.away.first))
        #expect(model.away.isEmpty)
        #expect(try await library.machine(named: "dev").usbDevices == nil)
    }
}
