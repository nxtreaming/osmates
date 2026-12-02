import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesHypervisor

// The Mac's devices coming and going on the controller's ports for them, and going back to macOS on every way out of a
// machine (ADR-0192).
@Suite(.timeLimit(.minutes(1))) struct XHCIHotPlugTests {
    static let connect: UInt64 = 1 << 17

    // A device whose answers the test gives, to see what the controller makes of them.
    final class Scripted: USBDevice, Sendable {
        let speed: UInt32
        let control = Mutex<[USBTransfer]>([])
        let input = Mutex<[USBTransfer]>([])
        let wake = Mutex<(@Sendable () -> Void)?>(nil)
        let stops = Mutex(0)

        init(speed: UInt32 = USBSpeed.high) {
            self.speed = speed
        }

        func connect(wake: @escaping @Sendable () -> Void) {
            self.wake.withLock { $0 = wake }
        }

        func reset() {}

        func controlTransfer(_ setup: USBSetup, data: Data) -> USBTransfer {
            control.withLock { $0.isEmpty ? .completed(Data()) : $0.removeFirst() }
        }

        func transferIn(endpoint: Int, length: Int) -> USBTransfer {
            input.withLock { $0.isEmpty ? .pending : $0.removeFirst() }
        }

        func transferOut(endpoint: Int, data: Data) -> USBTransfer {
            .completed(Data())
        }

        func stop() {
            stops.withLock { $0 += 1 }
        }

        func capture() throws -> DeviceState {
            throw HypervisorError.unsupported("saving a test device")
        }

        func restore(_ state: DeviceState) throws {}

        func wakePort() {
            wake.withLock { $0 }?()
        }
    }

    // The opener of a run, which hands out each fake once and counts the opens.
    final class Opener: Sendable {
        let connections: Mutex<[UInt64: FakeUSBHostConnection]>
        let opens = Mutex<[UInt64]>([])

        init(_ connections: [UInt64: FakeUSBHostConnection]) {
            self.connections = Mutex(connections)
        }

        func open(_ registryID: UInt64) throws -> any USBHostConnection {
            opens.withLock { $0.append(registryID) }
            guard let connection = connections.withLock({ $0[registryID] }) else { throw USBAttachFailure.gone }
            return connection
        }
    }

    final class Left: Sendable {
        let devices = Mutex<[UInt64]>([])
    }

    static func device(_ registryID: UInt64, _ connection: FakeUSBHostConnection) throws -> HostUSBDevice {
        let configuration = try #require(connection.configurationDescriptor(at: 0))
        return HostUSBDevice(
            registryID: registryID,
            descriptors: try USBDescriptors(device: connection.deviceDescriptor, configuration: configuration),
            name: "Device \(registryID)")
    }

    func passthrough(_ fixture: XHCITests, _ opener: Opener, left: Left = Left()) -> MachineUSBPassthrough {
        MachineUSBPassthrough(
            controller: fixture.controller, open: { try opener.open($0) }, pause: { _ in },
            left: { id in left.devices.withLock { $0.append(id) } })
    }

    // MARK: - The controller's ports

    @Test func plugsOnAFreeUSB2PortWithAPortStatusChange() throws {
        let fixture = XHCITests()
        fixture.start()
        let device = Scripted(speed: 1)
        #expect(try fixture.controller.plug(device, superSpeed: false) == 13)
        #expect(fixture.events().map { $0.kind == .portStatusChange ? $0.parameter >> 24 : 0 } == [13])
        let status = fixture.register(fixture.portRegister(13))
        #expect(status & 1 == 1, "connected")
        #expect(status & Self.connect != 0, "connect change")
        #expect(status & 0b10 == 0, "disabled until reset")
        #expect(status >> 5 & 0xF == 7, "polling")
        #expect(status >> 10 & 0xF == 1, "full speed")
        // The guest resets the port and addresses the device, as at boot.
        set(fixture, port: 13, Self.connect)
        let slot = try fixture.address(port: 13, speed: 1, packetSize: 64)
        #expect(slot == 1)
    }

    @Test func aSuperSpeedDeviceGoesOnAUSB3PortEnabledAtOnce() throws {
        let fixture = XHCITests()
        fixture.start()
        #expect(try fixture.controller.plug(Scripted(speed: 4), superSpeed: true) == 21)
        let status = fixture.register(fixture.portRegister(21))
        #expect(status & 0b11 == 0b11, "connected and enabled")
        #expect(status >> 5 & 0xF == 0, "U0")
        #expect(status >> 10 & 0xF == 4, "SuperSpeed")
        #expect(fixture.events().map { $0.parameter >> 24 } == [21])
        // A warm reset sets its own change bit beside the reset's.
        fixture.set(fixture.portRegister(21), 1 << 31 | 1 << 9)
        #expect(fixture.register(fixture.portRegister(21)) & (1 << 19 | 1 << 21) == 1 << 19 | 1 << 21)
    }

    @Test func neverTakesThePortsOfOSMatesOwnDevices() throws {
        let fixture = XHCITests()
        let ports = try (0..<8).map { _ in try fixture.controller.plug(Scripted(), superSpeed: false) }
        #expect(ports == Array(13...20))
        #expect(throws: XHCIController.PlugRefusal.full) { try fixture.controller.plug(Scripted(), superSpeed: false) }
        #expect(fixture.register(fixture.portRegister(9)) >> 10 & 0xF == 3, "sound keeps port 9")
        #expect(fixture.register(fixture.portRegister(10)) >> 10 & 0xF == 1, "the mouse keeps port 10")
        #expect(fixture.controller.unplug(port: 9) == nil)
        #expect(fixture.controller.unplug(port: 10) == nil)
        #expect(fixture.controller.unplug(port: 16) != nil)
        #expect(try fixture.controller.plug(Scripted(), superSpeed: false) == 16, "a freed port takes the next device")
    }

    // MARK: - OSMates' own devices that come and go with a setting (ADR-0198)

    @Test func aSwitchedDeviceComesAndGoesOnItsOwnPort() throws {
        let camera = XHCITests.Loopback()
        let fixture = XHCITests(onItsOwnQueue: false, switched: [XHCIController.cameraPort: camera])
        fixture.start()
        #expect(fixture.register(fixture.portRegister(11)) & 1 == 0, "empty until its setting is on")
        try fixture.controller.plug(switchedPort: 11)
        #expect(fixture.controller.isPlugged(port: 11))
        #expect(fixture.events().map { $0.parameter >> 24 } == [11])
        #expect(fixture.register(fixture.portRegister(11)) >> 10 & 0xF == 3, "high speed")
        try fixture.controller.plug(switchedPort: 11)
        #expect(fixture.events().isEmpty, "a second plug changes nothing")
        // The driver clears the change it handled, so that the unplug raises an event of its own (4.19.2).
        set(fixture, port: 11, Self.connect)
        #expect(fixture.controller.unplug(port: 11) === camera)
        #expect(fixture.events().map { $0.parameter >> 24 } == [11])
        #expect(try fixture.controller.plug(Scripted(), superSpeed: false) == 13, "the Mac's devices start at 13")
        try fixture.controller.plug(switchedPort: XHCIController.securityKeyPort)
        #expect(!fixture.controller.isPlugged(port: XHCIController.securityKeyPort), "no device of its own")
    }

    @Test func aRestoreTakesTheSwitchedDeviceAsTheSaveHadIt() throws {
        let camera = XHCITests.Loopback()
        let fixture = XHCITests(onItsOwnQueue: false, switched: [XHCIController.cameraPort: camera])
        fixture.start()
        try fixture.controller.plug(switchedPort: 11)
        _ = fixture.events()
        let plugged = try fixture.controller.capture()
        _ = fixture.controller.unplug(port: 11)
        let empty = try fixture.controller.capture()
        try fixture.controller.restore(plugged)
        fixture.controller.resume()
        #expect(fixture.controller.isPlugged(port: 11))
        try fixture.controller.restore(empty)
        fixture.controller.resume()
        #expect(!fixture.controller.isPlugged(port: 11))
    }

    @Test func plugsNothingWhileSavedOrOnceStopped() throws {
        let fixture = XHCITests()
        fixture.controller.quiesce()
        #expect(throws: XHCIController.PlugRefusal.notNow) { try fixture.controller.plug(Scripted(), superSpeed: true) }
        fixture.controller.resume()
        #expect(try fixture.controller.plug(Scripted(), superSpeed: true) == 21)
        let device = Scripted()
        let port = try fixture.controller.plug(device, superSpeed: false)
        fixture.controller.stop()
        #expect(device.stops.withLock { $0 } == 1, "the controller's stop stops the devices plugged in")
        #expect(throws: XHCIController.PlugRefusal.notNow) {
            try fixture.controller.plug(Scripted(), superSpeed: false)
        }
        #expect(fixture.controller.unplug(port: port) === device, "an unplug after the stop writes nothing")
    }

    @Test func aDevicePluggedWhileHaltedIsAnnouncedOnceTheControllerRuns() throws {
        let fixture = XHCITests()
        #expect(try fixture.controller.plug(Scripted(), superSpeed: false) == 13)
        // `start` expects the events of the ports with a device, which now include 13.
        fixture.set(0x40 + 0x38, 16)
        fixture.set(0x40 + 0x30, XHCITests.contexts, width: 8)
        fixture.set(0x40 + 0x18, XHCITests.commands | 1, width: 8)
        fixture.memory.store(XHCITests.events, at: XHCITests.segmentTable)
        fixture.memory.store(UInt32(16), at: XHCITests.segmentTable + 8)
        fixture.set(0x1028, 1)
        fixture.set(0x1038, XHCITests.events, width: 8)
        fixture.set(0x1030, XHCITests.segmentTable, width: 8)
        fixture.set(0x1020, 0b10)
        fixture.set(0x40, 0b101)
        #expect(fixture.events().map { $0.parameter >> 24 } == fixture.connected + [13])
    }

    @Test func anUnpluggedDeviceLeavesAnEmptyPortAndItsSlotReachesNothing() throws {
        let fixture = XHCITests()
        fixture.start()
        let device = Scripted()
        let port = try fixture.controller.plug(device, superSpeed: false)
        _ = fixture.events()
        // The driver clears the change it handled, so that the next one raises an event of its own (4.19.2).
        set(fixture, port: port, Self.connect)
        let slot = try fixture.configureBulk(port: UInt32(port))
        fixture.enqueue(fixture.bulkInRing, XHCITests.buffer, status: 64, control: 1 << 10 | 1 << 5 | 1 << 2)
        fixture.set(0x2000 + UInt64(slot) * 4, 3)
        #expect(fixture.nextEvent() == nil, "the device has nothing yet")
        #expect(fixture.controller.unplug(port: port) === device)
        let status = fixture.register(fixture.portRegister(port))
        #expect(status & 0b11 == 0, "empty and disabled")
        #expect(status & Self.connect != 0)
        #expect(status >> 10 & 0xF == 0)
        #expect(fixture.nextEvent().map { $0.parameter >> 24 } == UInt64(port))
        device.input.withLock { $0 = [.completed(Data(count: 8))] }
        device.wakePort()
        #expect(fixture.nextEvent() == nil, "a wake of a device that left serves nothing")
        // The driver stops the endpoint, which reports the TD it had, and disables the slot.
        let stopped = fixture.stopEndpoint(slot: slot, 3, suspend: false)
        #expect(stopped.first.map { $0.status >> 24 } == 26)
        #expect(fixture.command(10, slot: slot).map { $0.status >> 24 } == 1)
        #expect(device.stops.withLock { $0 } == 0, "the caller stops what it unplugged")
    }

    // A save between the unplug and the guest's Disable Slot: the restored slot owns nothing, and the port is empty.
    @Test func savesAndRestoresTheSlotOfAnUnpluggedDevice() throws {
        let fixture = XHCITests()
        fixture.start()
        let port = try fixture.controller.plug(Scripted(), superSpeed: false)
        _ = fixture.events()
        set(fixture, port: port, Self.connect)
        let slot = try fixture.configureBulk(port: UInt32(port))
        fixture.enqueue(fixture.bulkInRing, XHCITests.buffer, status: 64, control: 1 << 10 | 1 << 5 | 1 << 2)
        fixture.set(0x2000 + UInt64(slot) * 4, 3)
        #expect(fixture.controller.unplug(port: port) != nil)
        #expect(fixture.nextEvent().map { $0.parameter >> 24 } == UInt64(port))
        fixture.controller.quiesce()
        guard case .xhci(var saved) = try fixture.controller.capture() else {
            Issue.record("not the controller's state")
            return
        }
        #expect(saved.slots.contains { $0.id == Int(slot) && $0.port == port })
        // The empty port still on the slot is a state the controller cannot have.
        saved.owners[port - 1] = Int(slot)
        #expect(throws: HypervisorError.self) { try fixture.controller.restore(.xhci(saved)) }
        try fixture.restoreTheController()
        fixture.controller.resume()
        #expect(fixture.register(fixture.portRegister(port)) & 0b11 == 0, "empty and disabled")
        fixture.set(0x2000 + UInt64(slot) * 4, 3)
        #expect(fixture.nextEvent() == nil, "its TDs reach nothing")
        #expect(fixture.stopEndpoint(slot: slot, 3, suspend: false).first.map { $0.status >> 24 } == 26)
        #expect(fixture.command(10, slot: slot).map { $0.status >> 24 } == 1)
        #expect(try fixture.controller.plug(Scripted(), superSpeed: false) == port, "the port takes the next device")
    }

    @Test func aControlTransferThatWaitsEndsAtItsDevicesWake() throws {
        let fixture = XHCITests()
        fixture.start()
        let device = Scripted()
        let port = try fixture.controller.plug(device, superSpeed: false)
        _ = fixture.events()
        _ = try fixture.address(port: UInt32(port), speed: 3, packetSize: 64)
        device.control.withLock { $0 = [.pending] }
        fixture.controlTransfer(USBSetup(requestType: 0xC0, request: 1, length: 4), length: 4)
        #expect(fixture.nextEvent() == nil)
        device.control.withLock { $0 = [.completed(Data([9, 8, 7, 6]))] }
        device.wakePort()
        let event = try #require(fixture.nextEvent())
        #expect(event.status >> 24 == 1)
        #expect(fixture.memory.read(XHCITests.buffer, count: 4) == Data([9, 8, 7, 6]))
    }

    @Test(arguments: [(USBTransferFailure.babble, UInt32(3)), (.transaction, UInt32(4))])
    func aFailedTransferEndsItsTDWithTheBussCodeAndHaltsTheEndpoint(failure: USBTransferFailure, code: UInt32) throws {
        let fixture = XHCITests()
        fixture.start()
        let device = Scripted()
        let port = try fixture.controller.plug(device, superSpeed: false)
        _ = fixture.events()
        let slot = try fixture.configureBulk(port: UInt32(port))
        device.input.withLock { $0 = [.failed(failure)] }
        fixture.enqueue(fixture.bulkInRing, XHCITests.buffer, status: 64, control: 1 << 10 | 1 << 5 | 1 << 2)
        fixture.set(0x2000 + UInt64(slot) * 4, 3)
        #expect(fixture.nextEvent().map { $0.status >> 24 } == code)
        let context = try #require(fixture.memory.load(UInt32.self, at: XHCITests.output + 0x20 * 3))
        #expect(context & 0b111 == 2, "halted")
    }

    @Test func savesNoStateWithADeviceOfTheMacsPlugged() throws {
        let fixture = XHCITests()
        let device = try USBPassthroughDevice(
            name: "Drive", connection: FakeUSBHostDevices.flashDrive(),
            descriptors: USBPassthroughDescriptors(reading: FakeUSBHostDevices.flashDrive()),
            perform: { $0() }, pause: { _ in }, notice: { _ in })
        _ = try fixture.controller.plug(device, superSpeed: true)
        #expect(throws: HypervisorError.self) { try fixture.controller.capture() }
    }

    // MARK: - A machine's devices (detach on every way out)

    @Test func attachPutsTheDeviceOnAPortAndDetachGivesItBack() async throws {
        let fixture = XHCITests()
        fixture.start()
        let key = FakeUSBHostDevices.securityKey()
        let opener = Opener([2: key])
        let machine = passthrough(fixture, opener)
        try await machine.attach(Self.device(2, key))
        #expect(machine.attached == [2])
        #expect(fixture.register(fixture.portRegister(13)) >> 10 & 0xF == 1, "full speed on port 13")
        #expect(fixture.events().map { $0.parameter >> 24 } == [13])
        await #expect(throws: USBAttachFailure.alreadyAttached) { try await machine.attach(Self.device(2, key)) }
        machine.detach(2)
        #expect(machine.attached.isEmpty)
        #expect(fixture.register(fixture.portRegister(13)) & 1 == 0)
        try await eventually(timeout: .seconds(5), every: .milliseconds(5)) { key.closes == 1 }
        machine.detach(2)
        #expect(opener.opens.withLock { $0 } == [2], "the second attach opened nothing")
    }

    @Test func theGuestEnumeratesAndConfiguresAPluggedDevice() async throws {
        let fixture = XHCITests()
        fixture.start()
        let drive = FakeUSBHostDevices.flashDrive()
        let machine = passthrough(fixture, Opener([1: drive]))
        try await machine.attach(Self.device(1, drive))
        #expect(fixture.events().map { $0.parameter >> 24 } == [21])
        _ = try fixture.address(port: 21, speed: 4, packetSize: 512)
        fixture.controlTransfer(USBSetup(requestType: 0x80, request: 0x06, value: 0x0100, length: 18), length: 18)
        #expect(fixture.nextEventWithin().map { $0.status >> 24 } == 1)
        #expect(fixture.memory.read(XHCITests.buffer, count: 18) == drive.deviceDescriptor)
        fixture.controlTransfer(USBSetup(requestType: 0x00, request: 0x09, value: 1), length: 0)
        #expect(fixture.nextEventWithin().map { $0.status >> 24 } == 1)
        #expect(drive.calls.contains(.configure(1)) && drive.calls.contains(.pipe(0x81)))
        machine.stop()
    }

    @Test func aDeviceThatLeavesTheMacIsUnpluggedAndHeardOf() async throws {
        let fixture = XHCITests()
        fixture.start()
        let key = FakeUSBHostDevices.securityKey()
        let left = Left()
        let machine = passthrough(fixture, Opener([2: key]), left: left)
        try await machine.attach(Self.device(2, key))
        _ = fixture.events()
        set(fixture, port: 13, Self.connect)
        key.remove()
        try await eventually(timeout: .seconds(5), every: .milliseconds(5)) { left.devices.withLock { $0 } == [2] }
        #expect(machine.attached.isEmpty)
        #expect(fixture.nextEvent().map { $0.parameter >> 24 } == 13)
        #expect(fixture.register(fixture.portRegister(13)) & 1 == 0)
        try await eventually(timeout: .seconds(5), every: .milliseconds(5)) { key.closes == 1 }
    }

    @Test func theMachinesEndGivesEveryDeviceBack() async throws {
        let fixture = XHCITests()
        let key = FakeUSBHostDevices.securityKey()
        let drive = FakeUSBHostDevices.flashDrive()
        let machine = passthrough(fixture, Opener([1: drive, 2: key]))
        try await machine.attach(Self.device(1, drive))
        try await machine.attach(Self.device(2, key))
        machine.stop()
        fixture.controller.stop()
        #expect(machine.attached.isEmpty)
        try await eventually(timeout: .seconds(5), every: .milliseconds(5)) { drive.closes == 1 && key.closes == 1 }
        await #expect(throws: USBAttachFailure.self) { try await machine.attach(Self.device(1, drive)) }
        #expect(drive.closes == 1)
    }

    @Test func anAttachTheMachineEndedDuringGivesItsDeviceBack() async throws {
        let fixture = XHCITests()
        let key = FakeUSBHostDevices.securityKey()
        let (opened, release) = AsyncStream.makeStream(of: Void.self)
        let (asked, ask) = AsyncStream.makeStream(of: Void.self)
        let machine = MachineUSBPassthrough(
            controller: fixture.controller,
            open: { _ in
                ask.yield()
                for await _ in opened { break }
                return key
            }, pause: { _ in }, left: { _ in })
        let device = try Self.device(2, key)
        let attach = Task { try await machine.attach(device) }
        for await _ in asked { break }
        machine.stop()
        release.yield()
        await #expect(throws: USBAttachFailure.self) { try await attach.value }
        try await eventually(timeout: .seconds(5), every: .milliseconds(5)) { key.closes == 1 }
        #expect(fixture.register(fixture.portRegister(13)) & 1 == 0)
    }

    @Test func anAttachWithEveryPortTakenGivesItsDeviceBack() async throws {
        let fixture = XHCITests()
        let keys = (1...9).map { _ in FakeUSBHostDevices.securityKey() }
        let opener = Opener(Dictionary(uniqueKeysWithValues: keys.enumerated().map { (UInt64($0 + 1), $1) }))
        let machine = passthrough(fixture, opener)
        for (index, key) in keys.enumerated().dropLast() {
            try await machine.attach(Self.device(UInt64(index + 1), key))
        }
        await #expect(throws: USBAttachFailure.self) { try await machine.attach(Self.device(9, keys[8])) }
        #expect(machine.attached == Set(1...8))
        try await eventually(timeout: .seconds(5), every: .milliseconds(5)) { keys[8].closes == 1 }
        #expect(keys.dropLast().allSatisfy { $0.closes == 0 })
    }

    // The guest may choose any configuration it reads, not only the one macOS reports (ADR-0086 decision 17).
    @Test func aLimitedMachineRefusesANetworkAdapterInAnyConfiguration() async throws {
        let fixture = XHCITests()
        let modem = FakeUSBHostDevices.driveAndModem()
        let limit = USBNetworkLimit(egress: .blocked, sandbox: false)
        let machine = MachineUSBPassthrough(
            controller: fixture.controller, open: { _ in modem }, limit: limit, pause: { _ in }, left: { _ in })
        let device = try Self.device(5, modem)
        #expect(USBRefusal.policy(for: device, egress: .blocked, sandbox: false) == nil, "a drive, as macOS reports it")
        await #expect(throws: USBRefusal.networkClass(.communications, sandbox: false)) {
            try await machine.attach(device)
        }
        #expect(machine.attached.isEmpty)
        #expect(fixture.register(fixture.portRegister(13)) & 1 == 0)
        try await eventually(timeout: .seconds(5), every: .milliseconds(5)) { modem.closes == 1 }
    }

    @Test func aLimitThatComesLaterNamesTheDevicesItRefusesAndHoldsTheNextAttaches() async throws {
        let fixture = XHCITests()
        let modem = FakeUSBHostDevices.driveAndModem()
        let key = FakeUSBHostDevices.securityKey()
        let machine = passthrough(fixture, Opener([5: modem, 2: key]))
        try await machine.attach(Self.device(5, modem))
        try await machine.attach(Self.device(2, key))
        #expect(machine.limit(nil).isEmpty)

        let refused = machine.limit(USBNetworkLimit(egress: .allowlist, sandbox: true))

        #expect(refused == [5: .networkClass(.communications, sandbox: true)])
        #expect(machine.attached == [2, 5], "the runner detaches what the limit refuses")
        machine.detach(5)
        await #expect(throws: USBRefusal.networkClass(.communications, sandbox: true)) {
            try await machine.attach(Self.device(5, modem))
        }
        #expect(machine.attached == [2])
        machine.stop()
    }

    // A Bluetooth adapter and a camera go in with their isochronous endpoints, each streaming once the guest asks
    // (ADR-0208).
    @Test func attachesDevicesWithIsochronousEndpoints() async throws {
        let fixture = XHCITests()
        let adapter = FakeUSBHostDevices.bluetoothAdapter()
        let camera = FakeUSBHostDevices.webcam()
        let machine = passthrough(fixture, Opener([6: adapter, 7: camera]))
        let device = try Self.device(6, adapter)
        #expect(device.isochronous)
        try await machine.attach(device)
        try await machine.attach(Self.device(7, camera))
        #expect(machine.attached == [6, 7])
        #expect(fixture.register(fixture.portRegister(13)) & 1 == 1)
        #expect(fixture.register(fixture.portRegister(14)) & 1 == 1)
        machine.stop()
        try await eventually(timeout: .seconds(5), every: .milliseconds(5)) {
            adapter.closes == 1 && camera.closes == 1
        }
    }

    @Test func aFailedOpenTakesNoPort() async throws {
        let fixture = XHCITests()
        let machine = passthrough(fixture, Opener([:]))
        await #expect(throws: USBAttachFailure.gone) { try await machine.attach(FakeUSBDevices.securityKey()) }
        #expect(machine.attached.isEmpty)
        #expect(fixture.register(fixture.portRegister(13)) & 1 == 0)
    }

    // MARK: - Helpers

    func set(_ fixture: XHCITests, port: Int, _ bits: UInt64) {
        fixture.set(fixture.portRegister(port), bits | 1 << 9)
    }
}
