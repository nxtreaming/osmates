import Foundation
import OSMatesApplication
import OSMatesTesting
import Testing

@testable import OSMatesHypervisor

// A Bluetooth adapter's and a camera's isochronous endpoints as the guest drives them, against a fake of the pipes
// IOUSBHost gives: no device, and the Mac's stack's work runs inline (ADR-0208).
@Suite(.timeLimit(.minutes(1))) struct USBPassthroughIsochronousTests {
    static let setConfiguration = USBSetup(requestType: 0x00, request: 0x09, value: 1)

    static func setInterface(_ interface: UInt16, _ alternate: UInt16) -> USBSetup {
        USBSetup(requestType: 0x01, request: 0x0B, value: alternate, index: interface)
    }

    // Configured, with every request answered before the call returns.
    static func configured(_ connection: FakeUSBHostConnection) throws -> USBPassthroughDevice {
        let device = USBPassthroughDevice(
            registryID: 7, name: "Test Device", connection: connection,
            descriptors: try USBPassthroughDescriptors(reading: connection), perform: { $0() }, pause: { _ in },
            notice: { _ in })
        device.connect {}
        #expect(device.controlTransfer(setConfiguration, data: Data()) == .pending)
        #expect(device.controlTransfer(setConfiguration, data: Data()) == .completed(Data()))
        return device
    }

    static func select(_ device: USBPassthroughDevice, interface: UInt16, alternate: UInt16) {
        let setup = setInterface(interface, alternate)
        #expect(device.controlTransfer(setup, data: Data()) == .pending)
        #expect(device.controlTransfer(setup, data: Data()) == .completed(Data()))
    }

    static func packets(_ bytes: [[UInt8]]) -> Result<[Result<Data, USBHostFailure>], USBHostFailure> {
        .success(bytes.map { .success(Data($0)) })
    }

    // MARK: - Bluetooth

    // Alternate setting 0 of the voice interface reserves nothing: HCI runs over interrupt and bulk, and a TD on a
    // voice endpoint finds nothing declared.
    @Test func attachesABluetoothAdapterWithItsVoiceEndpointsIdle() async throws {
        let connection = FakeUSBHostDevices.bluetoothAdapter()
        let device = try Self.configured(connection)
        #expect(device.isochronousEndpoints().isEmpty)
        let calls = connection.calls
        #expect(calls.contains(.pipe(0x81)) && calls.contains(.pipe(0x82)) && calls.contains(.pipe(0x02)))
        #expect(!calls.contains(.pipe(0x83)) && !calls.contains(.pipe(0x03)), "no bandwidth for no bytes")
        // An HCI event on interrupt 0x81.
        #expect(device.transferIn(endpoint: 1, length: 16) == .pending)
        connection.send(.success(Data([0x0E, 0x04, 0x01, 0x03, 0x0C, 0x00])), on: 0x81)
        #expect(try await Self.eventually { device.transferIn(endpoint: 1, length: 16) != .pending })
        #expect(device.isochronousIn(endpoint: 0x83, maximum: 17) == .failed)
        #expect(connection.isochronousTransfers.isEmpty)
    }

    @Test func aVoiceSettingDeclaresItsEndpointsAndStreamsAtTheMacsFrames() throws {
        let connection = FakeUSBHostDevices.bluetoothAdapter()
        let device = try Self.configured(connection)
        Self.select(device, interface: 1, alternate: 2)
        #expect(
            device.isochronousEndpoints() == [
                0x83: USBIsochronousEndpoint(interval: 8, packetSize: 17),
                0x03: USBIsochronousEndpoint(interval: 8, packetSize: 17),
            ])
        #expect(connection.calls.contains(.pipe(0x83)) && connection.calls.contains(.pipe(0x03)))
        connection.setFrame(4000)

        #expect(device.isochronousIn(endpoint: 0x83, maximum: 17) == .missed)
        #expect(connection.isochronousTransfers.map(\.frame) == Array(4003...4010))
        #expect(connection.calls.contains(.readIsochronous(0x83, frame: 4003, [17])))
        connection.setFrame(4004)
        #expect(connection.completeIsochronous(on: 0x83, with: Self.packets([[1]])))
        #expect(connection.completeIsochronous(on: 0x83, with: Self.packets([[2]])))
        #expect(connection.heldIsochronous(on: 0x83) == 8, "each completion enqueued the next")
        #expect(connection.isochronousTransfers.suffix(2).map(\.frame) == [4011, 4012])
        #expect(device.isochronousIn(endpoint: 0x83, maximum: 17) == .moved(Data([1])))
        #expect(device.isochronousIn(endpoint: 0x83, maximum: 17) == .moved(Data([2])))
        #expect(device.isochronousIn(endpoint: 0x83, maximum: 17) == .missed)
    }

    @Test func voiceOutStartsWithItsPreroll() throws {
        let connection = FakeUSBHostDevices.bluetoothAdapter()
        let device = try Self.configured(connection)
        Self.select(device, interface: 1, alternate: 1)
        let packet = Data(repeating: 0xA5, count: 9)
        #expect(device.isochronousOut(endpoint: 0x03, data: packet) == .moved(Data()))
        #expect(connection.isochronousTransfers.isEmpty)
        #expect(device.isochronousOut(endpoint: 0x03, data: packet) == .moved(Data()))
        #expect(connection.calls.contains(.writeIsochronous(0x03, frame: 1003, [packet])))
        #expect(connection.calls.contains(.writeIsochronous(0x03, frame: 1004, [packet])))
        #expect(connection.calls.contains(.writeIsochronous(0x03, frame: 1005, [Data()])), "a zero-length packet")
        #expect(connection.heldIsochronous(on: 0x03) == 8)
    }

    // A new alternate setting ends the streams of the one before: their completions start nothing, and the guest's
    // TDs on them find no endpoint.
    @Test func aNewAlternateSettingEndsTheStreamsBefore() throws {
        let connection = FakeUSBHostDevices.bluetoothAdapter()
        let device = try Self.configured(connection)
        Self.select(device, interface: 1, alternate: 3)
        _ = device.isochronousIn(endpoint: 0x83, maximum: 25)
        let before = connection.isochronousTransfers.count
        Self.select(device, interface: 1, alternate: 0)
        #expect(device.isochronousEndpoints().isEmpty)
        #expect(connection.completeIsochronous(on: 0x83, with: .failure(.aborted)))
        #expect(connection.completeIsochronous(on: 0x83, with: Self.packets([[1]])))
        #expect(connection.isochronousTransfers.count == before)
        #expect(device.isochronousIn(endpoint: 0x83, maximum: 25) == .failed)
    }

    @Test func theDeviceLeavingEndsTheStream() throws {
        let connection = FakeUSBHostDevices.bluetoothAdapter()
        let device = try Self.configured(connection)
        Self.select(device, interface: 1, alternate: 1)
        _ = device.isochronousIn(endpoint: 0x83, maximum: 9)
        #expect(connection.completeIsochronous(on: 0x83, with: .failure(.gone)))
        #expect(connection.heldIsochronous(on: 0x83) == 7, "nothing more enqueued")
    }

    @Test func aResetOrAStopEndsEveryStream() throws {
        for ending in ["reset", "stop"] {
            let connection = FakeUSBHostDevices.bluetoothAdapter()
            let device = try Self.configured(connection)
            Self.select(device, interface: 1, alternate: 1)
            _ = device.isochronousIn(endpoint: 0x83, maximum: 9)
            if ending == "reset" { device.reset() } else { device.stop() }
            #expect(device.isochronousEndpoints().isEmpty, "\(ending)")
            #expect(connection.completeIsochronous(on: 0x83, with: Self.packets([[1]])))
            #expect(connection.heldIsochronous(on: 0x83) == 7, "\(ending)")
            #expect(device.isochronousIn(endpoint: 0x83, maximum: 9) == .failed)
        }
    }

    @Test func aStreamTheMacGivesNoFrameForStopsAndTheNextTDStartsIt() throws {
        let connection = FakeUSBHostDevices.bluetoothAdapter()
        let device = try Self.configured(connection)
        Self.select(device, interface: 1, alternate: 1)
        #expect(device.isochronousIn(endpoint: 0x83, maximum: 9) == .missed)
        #expect(connection.heldIsochronous(on: 0x83) == 8)
        connection.setFrame(nil)
        for _ in 0..<8 {
            #expect(connection.completeIsochronous(on: 0x83, with: Self.packets([[1]])))
        }
        #expect(connection.heldIsochronous(on: 0x83) == 0)
        connection.setFrame(2000)
        #expect(device.isochronousIn(endpoint: 0x83, maximum: 9) == .missed)
        #expect(connection.heldIsochronous(on: 0x83) == 8)
        #expect(connection.isochronousTransfers.suffix(8).map(\.frame) == Array(2003...2010))
    }

    @Test func aCompletionFromBeforeAResetReachesNoNewStream() throws {
        let connection = FakeUSBHostDevices.bluetoothAdapter()
        let device = try Self.configured(connection)
        Self.select(device, interface: 1, alternate: 1)
        _ = device.isochronousIn(endpoint: 0x83, maximum: 9)
        device.reset()
        #expect(device.controlTransfer(Self.setConfiguration, data: Data()) == .pending)
        #expect(device.controlTransfer(Self.setConfiguration, data: Data()) == .completed(Data()))
        Self.select(device, interface: 1, alternate: 1)
        _ = device.isochronousIn(endpoint: 0x83, maximum: 9)
        #expect(connection.heldIsochronous(on: 0x83) == 16)
        #expect(connection.completeIsochronous(on: 0x83, with: Self.packets([[9]])))
        #expect(connection.completeIsochronous(on: 0x83, with: Self.packets([[9]])))
        #expect(connection.heldIsochronous(on: 0x83) == 14, "the new stream enqueued nothing for them")
        #expect(device.isochronousIn(endpoint: 0x83, maximum: 9) == .missed, "nor kept their packets")
    }

    // MARK: - Camera

    // Two transactions of 960 bytes a microframe: a transfer is a frame's 8 intervals of 1920 bytes each.
    @Test func aCameraStreamsEachMicroframeAtHighSpeed() throws {
        let connection = FakeUSBHostDevices.webcam()
        let device = try Self.configured(connection)
        #expect(device.isochronousEndpoints().isEmpty)
        Self.select(device, interface: 1, alternate: 1)
        #expect(device.isochronousEndpoints() == [0x81: USBIsochronousEndpoint(interval: 1, packetSize: 1920)])
        #expect(device.isochronousIn(endpoint: 0x81, maximum: 1920) == .missed)
        #expect(connection.calls.contains(.readIsochronous(0x81, frame: 1003, Array(repeating: 1920, count: 8))))
        #expect(connection.heldIsochronous(on: 0x81) == 8)
        let frame = (0..<8).map { [UInt8($0), 0x0C] }
        #expect(connection.completeIsochronous(on: 0x81, with: Self.packets(frame)))
        #expect(connection.completeIsochronous(on: 0x81, with: Self.packets(frame)))
        for packet in frame {
            #expect(device.isochronousIn(endpoint: 0x81, maximum: 1920) == .moved(Data(packet)))
        }
    }

    // MARK: - Helpers

    static func eventually(_ condition: @escaping () -> Bool) async throws -> Bool {
        try await Waiting.until(on: ContinuousClock(), timeout: .seconds(5), every: .milliseconds(5), condition)
    }
}
