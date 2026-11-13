import Foundation
import Testing

@testable import OSMatesHypervisor

// The devices show the IDs of ADR-0057's table, which these tests spell out themselves.
@Suite struct DeviceIdentifiersTests {
    static func deviceDescriptor(of device: any USBBuiltInDevice) -> [UInt8]? {
        device.control(USBSetup(requestType: 0x80, request: 0x06, value: 0x0100, length: 18), data: Data())
            .map { [UInt8]($0) }
    }

    // The US English string a descriptor's index names.
    static func string(_ index: UInt8, of device: any USBBuiltInDevice) -> String? {
        guard
            let bytes = device.control(
                USBSetup(requestType: 0x80, request: 0x06, value: 0x0300 | UInt16(index), index: 0x0409, length: 255),
                data: Data()), bytes.count >= 2
        else { return nil }
        let units = stride(from: 2, to: bytes.count - 1, by: 2).map {
            UInt16(bytes[bytes.startIndex + $0]) | UInt16(bytes[bytes.startIndex + $0 + 1]) << 8
        }
        return String(decoding: units, as: UTF16.self)
    }

    @Test func usbDevicesShowTheTablesIDs() throws {
        let image = FileManager.default.temporaryDirectory.appending(path: "osmates-ids-\(UUID().uuidString).iso")
        try Data(count: OpticalDrive.blockSize).write(to: image)
        defer { try? FileManager.default.removeItem(at: image) }
        let devices: [(any USBBuiltInDevice, [UInt8])] = [
            (USBHIDDevice(.keyboard), [0x09, 0x12, 0x01, 0x00]),
            (USBHIDDevice(.tablet), [0x09, 0x12, 0x02, 0x00]),
            (USBHIDDevice(.mouse), [0x09, 0x12, 0x06, 0x00]),
            (
                USBMassStorage(drive: try OpticalDrive(image: image, serial: "0123456789AB"), serial: "0123456789AB"),
                [0x09, 0x12, 0x03, 0x00]
            ),
            (USBSerialPort(serial: "0123456789AB"), [0x09, 0x12, 0x05, 0x00]),
            // The ID the table had left unused since ADR-0042 (ADR-0099).
            (
                USBAudioDevice(sound: MachineSound(settings: .quiet, host: nil, report: { _ in }, perform: { $0() })),
                [0x09, 0x12, 0x04, 0x00]
            ),
            (
                USBVideoDevice(
                    source: USBVideoDeviceTests.Source(), serial: "1", now: { .zero }, after: { _, _ in }),
                [0x09, 0x12, 0x07, 0x00]
            ),
        ]
        for (device, ids) in devices {
            let descriptor = try #require(Self.deviceDescriptor(of: device))
            #expect(Array(descriptor[8..<12]) == ids, "\(type(of: device))")
            #expect(Self.string(descriptor[14], of: device) == "OSMates", "the manufacturer")
        }
        let ids = [
            DeviceIdentifiers.keyboard, DeviceIdentifiers.tablet, DeviceIdentifiers.opticalDrive,
            DeviceIdentifiers.serialPort, DeviceIdentifiers.audio, DeviceIdentifiers.mouse, DeviceIdentifiers.camera,
        ]
        #expect(Set(ids).count == 7)
        #expect(DeviceIdentifiers.audioProduct == "OSMates Audio")
    }

    // pid.codes' test range, apart from the ID the device-ids step gives a clone's serial port (ADR-0113).
    @Test func theMouseIsATestID() throws {
        #expect(DeviceIdentifiers.mouse == USBDeviceID(vendor: 0x1209, product: 0x0006))
        #expect(DeviceIdentifiers.mouse != USBDeviceID("1209:000f"))
        let descriptor = try #require(Self.deviceDescriptor(of: USBHIDDevice(.mouse)))
        #expect(Self.string(descriptor[15], of: USBHIDDevice(.mouse)) == "OSMates USB Mouse")
        #expect(Self.string(descriptor[16], of: USBHIDDevice(.mouse)) == "3")
    }

    // What the guest agent finds its port by (ADR-0040): the port's product string, which the bootstrap holds. The
    // function and its communications interface name it too, so the function the agent opens reports it.
    @Test func serialPortIsNamedAsTheBootstrapSays() throws {
        let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bootstrap = try JSONDecoder().decode(
            Bootstrap.self,
            from: Data(contentsOf: repository.appending(path: "osmates-agent/tests/fixtures/bootstrap.json")))
        let port = USBSerialPort(serial: "0123456789AB")
        let descriptor = try #require(Self.deviceDescriptor(of: port))
        let configuration = try #require(
            port.control(USBSetup(requestType: 0x80, request: 0x06, value: 0x0200, length: 255), data: Data())
                .map { [UInt8]($0) })
        // iProduct, the association's iFunction and the communications interface's iInterface.
        for index in [descriptor[15], configuration[16], configuration[25]] {
            #expect(Self.string(index, of: port) == bootstrap.channels.serialPort.product, "string \(index)")
        }
        #expect(bootstrap.channels.serialPort.product == "OSMates Serial Port")
    }

    // A test's IDs change the port's IDs and nothing else, which the Windows suite's device-ids step relies on.
    @Test func serialPortTakesATestsIDs() throws {
        let id = try #require(USBDeviceID("1209:000f"))
        #expect(id == USBDeviceID(vendor: 0x1209, product: 0x000F) && id.description == "1209:000f")
        let port = USBSerialPort(serial: "0123456789AB", id: id)
        let descriptor = try #require(Self.deviceDescriptor(of: port))
        #expect(Array(descriptor[8..<12]) == [0x09, 0x12, 0x0F, 0x00])
        #expect(Self.string(descriptor[15], of: port) == "OSMates Serial Port")
        for text in [
            "", "1209", "1209:5", "1209:00005", "12g9:0005", "1209:0005:0001", " 1209:0005", "+209:0005",
            "1209:-000", "1209:000\u{FF15}", "1209:0\u{FF15}",
        ] {
            #expect(USBDeviceID(text) == nil, "\(text)")
        }
    }

    // Every function has OSMates' subsystem, the host bridge too; the device IDs stay QEMU's and VIRTIO's.
    @Test func pciFunctionsShowTheTablesIDs() throws {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 4096)
        defer { pointer.deallocate() }
        let memory = GuestMemory(base: 0x4000_0000, size: 1 << 20, pointer: pointer)
        let nvme = NVMeController(
            memory: memory, storage: ScriptedBlockStorage(), serial: "TEST", namespaceUUID: UUID(),
            subsystemUUID: UUID(), interruptLine: { _ in }, sendMessage: { _, _ in })
        defer { nvme.close() }
        let host = PCIHost(devices: [
            1: XHCIController(
                memory: memory, devices: [], interruptLine: { _ in }, sendMessage: { _, _ in }, guestClock: { .zero }),
            2: nvme,
            3: VirtioGPU(memory: memory, width: 1280, height: 800, interruptLine: { _ in }, sendMessage: { _, _ in }),
        ])
        for (device, ids) in [0: 0x0008_1B36, 1: 0x000D_1B36, 2: 0x0010_1B36, 3: 0x1050_1AF4] as [UInt64: UInt64] {
            #expect(host.read(at: device << 15, width: 4) == ids, "device \(device)")
            #expect(host.read(at: device << 15 | 0x2C, width: 4) == 0x1101_1AF4, "device \(device)")
        }

        // A Linux machine's root port carries the subsystem in its capability (ADR-0178).
        let port = PCIRootPort(
            below: XHCIController(
                memory: memory, devices: [], interruptLine: { _ in }, sendMessage: { _, _ in }, guestClock: { .zero },
                expressEndpoint: true),
            interruptLine: { _ in })
        #expect(port.readConfiguration(at: 0, width: 4) == 0x000C_1B36)
        let subsystem = try #require(port.capabilityOffsets.first)
        #expect(port.readConfiguration(at: subsystem, width: 1) == 0x0D)
        #expect(port.readConfiguration(at: subsystem + 4, width: 4) == 0x1101_1AF4)
    }

    // SPC-3 4.4.1: up to 8 graphic ASCII characters, which INQUIRY pads with spaces.
    @Test func t10VendorIsAVendorIdentification() throws {
        let vendor = Array(DeviceIdentifiers.t10Vendor.utf8)
        #expect((1...8).contains(vendor.count) && vendor.allSatisfy { (0x21...0x7E).contains($0) })
        let image = FileManager.default.temporaryDirectory.appending(path: "osmates-ids-\(UUID().uuidString).iso")
        try Data(count: OpticalDrive.blockSize).write(to: image)
        defer { try? FileManager.default.removeItem(at: image) }
        let drive = try OpticalDrive(image: image, serial: "0123456789AB")
        guard case .data(let inquiry) = drive.execute([0x12, 0, 0, 0, 36, 0]) else {
            Issue.record("no INQUIRY data")
            return
        }
        #expect(String(decoding: inquiry[8..<16], as: UTF8.self) == "OSMates ")
    }
}

private struct Bootstrap: Decodable {
    struct Channels: Decodable {
        struct SerialPort: Decodable {
            let product: String
        }

        let vsockPort: Int
        let serialPort: SerialPort
    }

    let channels: Channels
}
