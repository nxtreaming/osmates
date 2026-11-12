import Foundation
import OSMatesApplication
import OSMatesTesting

@testable import OSMatesHypervisor

// A device of the Mac's as a guest's drivers drive it: every setup packet, transfer and reset a guest can send, the
// device's descriptors served from the Mac's copy, a configuration of the input's own among them, and what the Mac's
// stack answers, given by the input: results and failures, interfaces not ready yet, refused configurations (ADR-0192).
// Work on the Mac's stack runs inline and each completion comes when the input delivers it, so an input runs the same
// each time.
enum USBPassthroughFuzz {
    enum Host: Int, CaseIterable {
        case deliver, notReady, refuseConfiguration
    }

    static let target = FuzzTarget(
        name: "usb-passthrough", maximumSize: 4096, words: [0, 8, 13, 31, 64, 512, 1024, 0x0100, 0x0200, 0x03EE],
        tokens: [Array("USBC".utf8)], seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let connection = ScriptedConnection(configuration: configuration(&input))
        guard let descriptors = try? USBPassthroughDescriptors(reading: connection) else { return }
        let device = USBPassthroughDevice(
            registryID: 1, name: "fuzz", connection: connection, descriptors: descriptors, perform: { $0() },
            pause: { _ in }, notice: { _ in })
        device.connect {}
        USBDeviceFuzz.run(device, &input) { input in
            switch Host.allCases[input.choice(Host.allCases.count)] {
            case .deliver: connection.deliver(result(&input))
            case .notReady: connection.setNotReadyOpens(input.choice(8))
            case .refuseConfiguration: connection.setConfigureFailure(input.flag() ? failure(&input) : nil)
            }
        }
        device.stop()
    }

    // The flash drive's, the security key's with its alternate setting, or the input's bytes.
    static func configuration(_ input: inout FuzzInput) -> Data {
        switch input.choice(3) {
        case 0: FakeUSBHostDevices.flashDrive().configurationDescriptor(at: 0) ?? Data()
        case 1: FakeUSBHostDevices.securityKey().configurationDescriptor(at: 0) ?? Data()
        default: Data(input.bytes(upTo: 512))
        }
    }

    static let failures: [USBHostFailure] = [
        .stalled, .overrun, .notReady, .gone, .notResponding, .aborted, .failed(-536_870_212),
    ]

    static func failure(_ input: inout FuzzInput) -> USBHostFailure {
        failures[input.choice(failures.count)]
    }

    static func result(_ input: inout FuzzInput) -> Result<Data, USBHostFailure> {
        input.flag() ? .success(Data(input.bytes(upTo: 1024))) : .failure(failure(&input))
    }

    // Holds each request and transfer until the input delivers a result to the oldest; GET_STATUS, which the device
    // waits on while an interface gets ready, is answered on a queue of its own.
    final class ScriptedConnection: USBHostConnection, @unchecked Sendable {
        let speed = USBConnectionSpeed.high
        let deviceDescriptor = FakeUSBHostDevices.device(vendor: 0x1209, product: 0x0001, usb: 0x0200, packetSize: 64)
        private let configuration: Data
        private let statusQueue = DispatchQueue(label: "com.osmates.fuzz.usb-passthrough")
        private let lock = NSLock()
        private var held: [@Sendable (Result<Data, USBHostFailure>) -> Void] = []
        private var notReadyOpens = 0
        private var configureFailure: USBHostFailure?

        init(configuration: Data) {
            self.configuration = configuration
        }

        func setNotReadyOpens(_ count: Int) {
            lock.withLock { notReadyOpens = count }
        }

        func setConfigureFailure(_ failure: USBHostFailure?) {
            lock.withLock { configureFailure = failure }
        }

        func deliver(_ result: Result<Data, USBHostFailure>) {
            let completion = lock.withLock { held.isEmpty ? nil : held.removeFirst() }
            completion?(result)
        }

        func hold(_ completion: @escaping @Sendable (Result<Data, USBHostFailure>) -> Void) {
            lock.withLock { held.append(completion) }
        }

        func configurationDescriptor(at index: UInt8) -> Data? {
            index == 0 ? configuration : nil
        }

        func request(
            _ request: USBDeviceRequest, data: Data,
            completion: @escaping @Sendable (Result<Data, USBHostFailure>) -> Void
        ) {
            guard request != .deviceStatus else {
                statusQueue.async { completion(.success(Data([0, 0]))) }
                return
            }
            hold(completion)
        }

        func configure(_ value: UInt8) throws(USBHostFailure) {
            if let failure = lock.withLock({ configureFailure }) { throw failure }
        }

        func openInterface(_ number: UInt8) throws(USBHostFailure) -> any USBHostInterface {
            let notReady = lock.withLock {
                defer { notReadyOpens = max(0, notReadyOpens - 1) }
                return notReadyOpens > 0
            }
            if notReady { throw .notReady }
            return Interface(connection: self)
        }

        func onRemoval(_ removed: @escaping @Sendable () -> Void) {}

        func close() {
            lock.withLock { held = [] }
        }

        final class Interface: USBHostInterface, @unchecked Sendable {
            let connection: ScriptedConnection

            init(connection: ScriptedConnection) {
                self.connection = connection
            }

            func selectAlternateSetting(_ alternate: UInt8) throws(USBHostFailure) {}

            func pipe(_ address: UInt8) throws(USBHostFailure) -> any USBHostPipe {
                Pipe(connection: connection)
            }

            func close() {}
        }

        final class Pipe: USBHostPipe, @unchecked Sendable {
            let connection: ScriptedConnection

            init(connection: ScriptedConnection) {
                self.connection = connection
            }

            func read(_ length: Int, completion: @escaping @Sendable (Result<Data, USBHostFailure>) -> Void) {
                connection.hold { result in completion(result.map { $0.prefix(length) }) }
            }

            func write(_ data: Data, completion: @escaping @Sendable (Result<Data, USBHostFailure>) -> Void) {
                connection.hold { result in completion(result.map { _ in Data() }) }
            }

            func clearStall() throws(USBHostFailure) {}
        }
    }

    // MARK: - Seeds, as USBPassthroughDeviceTests and a guest's drivers drive the device

    struct Program {
        var device = USBDeviceFuzz.Program()

        mutating func deliver(_ data: [UInt8]) {
            device.operation(.host)
            device.program.choice(Host.deliver.rawValue, of: Host.allCases.count)
            device.program.flag(true)
            device.program.bytes(data)
        }

        mutating func fail(_ failure: USBHostFailure) {
            device.operation(.host)
            device.program.choice(Host.deliver.rawValue, of: Host.allCases.count)
            device.program.flag(false)
            device.program.choice(failures.firstIndex(of: failure) ?? 0, of: failures.count)
        }

        mutating func notReady(_ count: Int) {
            device.operation(.host)
            device.program.choice(Host.notReady.rawValue, of: Host.allCases.count)
            device.program.choice(count, of: 8)
        }

        // The forwarded request, answered.
        mutating func forward(_ setup: USBSetup, answer: [UInt8], _ data: [UInt8] = []) {
            device.control(setup, data)
            deliver(answer)
            device.control(setup, data)
        }
    }

    static var seeds: [FuzzSeed] {
        let setConfiguration = USBSetup(requestType: 0x00, request: 0x09, value: 1)
        var drive = Program()
        drive.device.program.choice(0, of: 3)
        drive.device.control(USBSetup(requestType: 0x80, request: 0x06, value: 0x0100, length: 64))
        drive.device.control(USBSetup(requestType: 0x80, request: 0x06, value: 0x0200, length: 9))
        drive.device.control(USBSetup(requestType: 0x80, request: 0x06, value: 0x0200, length: 32))
        drive.forward(USBSetup(requestType: 0x80, request: 0x06, value: 0x03EE, length: 18), answer: [2, 3])
        drive.notReady(2)
        drive.device.control(setConfiguration)
        drive.forward(USBSetup(requestType: 0xA1, request: 0xFE, length: 1), answer: [0])
        drive.device.command([0x12, 0, 0, 0, 36, 0], expecting: 36)
        drive.deliver([])
        drive.device.command([0x12, 0, 0, 0, 36, 0], expecting: 36)
        drive.device.transferIn(1, 36)
        drive.deliver(Array(repeating: 0x20, count: 36))
        drive.device.transferIn(1, 36)
        drive.device.transferIn(1, 13)
        drive.fail(.stalled)
        drive.device.transferIn(1, 13)
        drive.device.control(USBSetup(requestType: 0x02, request: 0x01, index: 0x81))
        drive.device.transferIn(1, 13)
        drive.fail(.overrun)
        drive.device.transferIn(1, 13)
        drive.device.operation(.reset)

        var key = Program()
        key.device.program.choice(1, of: 3)
        key.device.control(setConfiguration)
        key.device.control(USBSetup(requestType: 0x01, request: 0x0B, value: 1, index: 1))
        key.device.control(USBSetup(requestType: 0x81, request: 0x0A, index: 1, length: 1))
        key.forward(USBSetup(requestType: 0x81, request: 0x06, value: 0x2200, length: 34), answer: [0x06, 0xD0, 0xF1])
        key.device.transferOut(1, Array(repeating: 0, count: 64))
        key.deliver([])
        key.device.transferOut(1, Array(repeating: 0, count: 64))
        key.device.transferIn(1, 64)
        key.device.operation(.suspend)
        key.device.program.flag(true)
        key.deliver(Array(repeating: 1, count: 64))
        key.device.operation(.suspend)
        key.device.program.flag(false)
        key.device.transferIn(1, 8)
        key.device.control(USBSetup(requestType: 0x00, request: 0x03, value: 1))
        key.device.control(USBSetup(requestType: 0x00, request: 0x03, value: 2))
        key.device.control(USBSetup(requestType: 0x00, request: 0x09, value: 0))

        var own = Program()
        own.device.program.choice(2, of: 3)
        own.device.program.bytes([UInt8](FakeUSBHostDevices.securityKey().configurationDescriptor(at: 0) ?? Data()))
        own.device.control(setConfiguration)
        own.device.control(USBSetup(requestType: 0x01, request: 0x0B, value: 1, index: 1))
        own.device.transferIn(2, 64)
        own.fail(.gone)
        own.device.transferIn(2, 64)
        return [
            FuzzSeed("flash-drive", drive.device.program.bytes), FuzzSeed("security-key", key.device.program.bytes),
            FuzzSeed("own-configuration", own.device.program.bytes),
        ]
    }
}
