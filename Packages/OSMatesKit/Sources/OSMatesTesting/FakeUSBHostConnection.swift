import Foundation
import OSMatesApplication

// A device of the Mac opened for the engine, as a test scripts it: its descriptors, what its default control endpoint
// and its pipes answer, interfaces the Mac has not set up yet, and its removal (ADR-0192). Each completion runs later on
// a queue of the fake's own, as IOUSBHost's do; a read with nothing queued waits for the test, as an endpoint with no
// data does, and an isochronous transfer waits until the test completes it (ADR-0208).
public final class FakeUSBHostConnection: USBHostConnection, @unchecked Sendable {
    public enum Call: Hashable, Sendable {
        case request(USBDeviceRequest, Data)
        case configure(UInt8)
        case openInterface(UInt8)
        case selectAlternate(interface: UInt8, UInt8)
        case pipe(UInt8)
        case read(UInt8, Int)
        case write(UInt8, Data)
        case clearStall(UInt8)
        case readIsochronous(UInt8, frame: UInt64, [Int])
        case writeIsochronous(UInt8, frame: UInt64, [Data])
        case closeInterface(UInt8)
        case close
    }

    public typealias Completion = @Sendable (Result<Data, USBHostFailure>) -> Void

    private struct State {
        var calls: [Call] = []
        var answers: [USBDeviceRequest: Result<Data, USBHostFailure>] = [:]
        var holdsRequests = false
        var heldRequests: [(USBDeviceRequest, Completion)] = []
        var statusAnswers: [Result<Data, USBHostFailure>] = []
        var notReadyOpens = 0
        var openFailure: USBHostFailure?
        var configureFailure: USBHostFailure?
        var reads: [UInt8: [Result<Data, USBHostFailure>]] = [:]
        var heldReads: [(UInt8, Int, Completion)] = []
        var writeAnswer: Result<Data, USBHostFailure> = .success(Data())
        var holdsWrites = false
        var heldWrites: [(UInt8, Completion)] = []
        var removed: (@Sendable () -> Void)?
        var frame: UInt64? = 1000
        var heldIsochronous: [(UInt8, USBIsochronousCompletion)] = []
    }

    public let speed: USBConnectionSpeed
    public let deviceDescriptor: Data
    private let configurations: [Data]
    private let queue = DispatchQueue(label: "com.osmates.testing.usb-host")
    private let lock = NSLock()
    private var state = State()

    public init(speed: USBConnectionSpeed, device: Data, configurations: [Data]) {
        self.speed = speed
        deviceDescriptor = device
        self.configurations = configurations
    }

    public var calls: [Call] {
        lock.withLock { state.calls }
    }

    public var closes: Int {
        lock.withLock { state.calls.count { $0 == .close } }
    }

    // MARK: - Script

    public func answer(_ request: USBDeviceRequest, with result: Result<Data, USBHostFailure>) {
        lock.withLock { state.answers[request] = result }
    }

    // Requests without a scripted answer wait for `completeRequest`.
    public func holdRequests() {
        lock.withLock { state.holdsRequests = true }
    }

    public func completeRequest(with result: Result<Data, USBHostFailure>) {
        let held = lock.withLock { state.heldRequests.isEmpty ? nil : state.heldRequests.removeFirst() }
        if let held { queue.async { held.1(result) } }
    }

    // GET_STATUS answers these first, then two zero bytes.
    public func answerStatus(_ answers: [Result<Data, USBHostFailure>]) {
        lock.withLock { state.statusAnswers = answers }
    }

    // That many opens of an interface answer `notReady` first, as while the Mac sets the configuration up.
    public func failOpens(notReady count: Int) {
        lock.withLock { state.notReadyOpens = count }
    }

    public func failOpens(with failure: USBHostFailure) {
        lock.withLock { state.openFailure = failure }
    }

    public func failConfigure(with failure: USBHostFailure?) {
        lock.withLock { state.configureFailure = failure }
    }

    // What the endpoint sends next, or how its next read ends; a read that waits takes it at once.
    public func send(_ result: Result<Data, USBHostFailure>, on address: UInt8) {
        let held = lock.withLock { () -> (UInt8, Int, Completion)? in
            guard let index = state.heldReads.firstIndex(where: { $0.0 == address }) else {
                state.reads[address, default: []].append(result)
                return nil
            }
            return state.heldReads.remove(at: index)
        }
        if let held { queue.async { held.2(result) } }
    }

    public func answerWrites(with result: Result<Data, USBHostFailure>) {
        lock.withLock { state.writeAnswer = result }
    }

    // Writes wait for `completeWrite`.
    public func holdWrites() {
        lock.withLock { state.holdsWrites = true }
    }

    public func completeWrite(with result: Result<Data, USBHostFailure>) {
        let held = lock.withLock { state.heldWrites.isEmpty ? nil : state.heldWrites.removeFirst() }
        if let held { queue.async { held.1(result) } }
    }

    // The Mac controller's frame that `currentFrame` answers.
    public func setFrame(_ frame: UInt64?) {
        lock.withLock { state.frame = frame }
    }

    // The isochronous transfers on the endpoint that wait for `completeIsochronous`.
    public func heldIsochronous(on address: UInt8) -> Int {
        lock.withLock { state.heldIsochronous.count { $0.0 == address } }
    }

    // The endpoint's oldest isochronous transfer ends so, on the fake's queue; returns once its completion ran, or
    // false when none waits.
    @discardableResult
    public func completeIsochronous(
        on address: UInt8, with result: Result<[Result<Data, USBHostFailure>], USBHostFailure>
    ) -> Bool {
        let held = lock.withLock { () -> USBIsochronousCompletion? in
            guard let index = state.heldIsochronous.firstIndex(where: { $0.0 == address }) else { return nil }
            return state.heldIsochronous.remove(at: index).1
        }
        guard let held else { return false }
        queue.sync { held(result) }
        return true
    }

    // The isochronous transfers enqueued so far, as (endpoint, frame, intervals).
    public var isochronousTransfers: [(address: UInt8, frame: UInt64, intervals: Int)] {
        calls.compactMap { call in
            switch call {
            case .readIsochronous(let address, let frame, let lengths): (address, frame, lengths.count)
            case .writeIsochronous(let address, let frame, let packets): (address, frame, packets.count)
            default: nil
            }
        }
    }

    // The device leaves the Mac.
    public func remove() {
        let removed = lock.withLock {
            defer { state.removed = nil }
            return state.removed
        }
        if let removed { queue.async(execute: removed) }
    }

    // MARK: - USBHostConnection

    public func configurationDescriptor(at index: UInt8) -> Data? {
        configurations.indices.contains(Int(index)) ? configurations[Int(index)] : nil
    }

    public func request(_ request: USBDeviceRequest, data: Data, completion: @escaping Completion) {
        let result = lock.withLock { () -> Result<Data, USBHostFailure>? in
            state.calls.append(.request(request, data))
            if request == .deviceStatus {
                return state.statusAnswers.isEmpty ? .success(Data([0, 0])) : state.statusAnswers.removeFirst()
            }
            if let answer = state.answers[request] { return answer }
            guard !state.holdsRequests else {
                state.heldRequests.append((request, completion))
                return nil
            }
            return .success(request.isIn ? Data(repeating: 0xA5, count: Int(request.length)) : Data())
        }
        if let result { queue.async { completion(result) } }
    }

    public func configure(_ value: UInt8) throws(USBHostFailure) {
        let failure = lock.withLock {
            state.calls.append(.configure(value))
            return state.configureFailure
        }
        if let failure { throw failure }
    }

    public func openInterface(_ number: UInt8) throws(USBHostFailure) -> any USBHostInterface {
        let failure = lock.withLock { () -> USBHostFailure? in
            state.calls.append(.openInterface(number))
            if state.notReadyOpens > 0 {
                state.notReadyOpens -= 1
                return .notReady
            }
            return state.openFailure
        }
        if let failure { throw failure }
        return Interface(connection: self, number: number)
    }

    public func onRemoval(_ removed: @escaping @Sendable () -> Void) {
        lock.withLock { state.removed = removed }
    }

    public func currentFrame() -> UInt64? {
        lock.withLock { state.frame }
    }

    public func close() {
        lock.withLock {
            state.calls.append(.close)
            state.removed = nil
        }
    }

    fileprivate func record(_ call: Call) {
        lock.withLock { state.calls.append(call) }
    }

    fileprivate func read(_ address: UInt8, _ length: Int, _ completion: @escaping Completion) {
        let result = lock.withLock { () -> Result<Data, USBHostFailure>? in
            state.calls.append(.read(address, length))
            guard var queued = state.reads[address], !queued.isEmpty else {
                state.heldReads.append((address, length, completion))
                return nil
            }
            let next = queued.removeFirst()
            state.reads[address] = queued
            return next
        }
        if let result { queue.async { completion(result) } }
    }

    fileprivate func isochronous(_ call: Call, _ address: UInt8, _ completion: @escaping USBIsochronousCompletion) {
        lock.withLock {
            state.calls.append(call)
            state.heldIsochronous.append((address, completion))
        }
    }

    fileprivate func write(_ address: UInt8, _ data: Data, _ completion: @escaping Completion) {
        let result = lock.withLock { () -> Result<Data, USBHostFailure>? in
            state.calls.append(.write(address, data))
            guard !state.holdsWrites else {
                state.heldWrites.append((address, completion))
                return nil
            }
            return state.writeAnswer
        }
        if let result { queue.async { completion(result) } }
    }

    private final class Interface: USBHostInterface, @unchecked Sendable {
        let connection: FakeUSBHostConnection
        let number: UInt8

        init(connection: FakeUSBHostConnection, number: UInt8) {
            self.connection = connection
            self.number = number
        }

        func selectAlternateSetting(_ alternate: UInt8) throws(USBHostFailure) {
            connection.record(.selectAlternate(interface: number, alternate))
        }

        func pipe(_ address: UInt8) throws(USBHostFailure) -> any USBHostPipe {
            connection.record(.pipe(address))
            return Pipe(connection: connection, address: address)
        }

        func close() {
            connection.record(.closeInterface(number))
        }
    }

    private final class Pipe: USBHostPipe, @unchecked Sendable {
        let connection: FakeUSBHostConnection
        let address: UInt8

        init(connection: FakeUSBHostConnection, address: UInt8) {
            self.connection = connection
            self.address = address
        }

        func read(_ length: Int, completion: @escaping Completion) {
            connection.read(address, length, completion)
        }

        func write(_ data: Data, completion: @escaping Completion) {
            connection.write(address, data, completion)
        }

        func clearStall() throws(USBHostFailure) {
            connection.record(.clearStall(address))
        }

        func readIsochronous(_ lengths: [Int], frame: UInt64, completion: @escaping USBIsochronousCompletion) {
            connection.isochronous(.readIsochronous(address, frame: frame, lengths), address, completion)
        }

        func writeIsochronous(_ packets: [Data], frame: UInt64, completion: @escaping USBIsochronousCompletion) {
            connection.isochronous(.writeIsochronous(address, frame: frame, packets), address, completion)
        }
    }
}

// Devices of the Mac's as their bytes describe them, for the tests of the engine's passthrough.
public enum FakeUSBHostDevices {
    // A USB 3 flash drive: Bulk-Only mass storage on bulk endpoints 0x81 and 0x02, at SuperSpeed.
    public static func flashDrive() -> FakeUSBHostConnection {
        FakeUSBHostConnection(
            speed: .superSpeed,
            device: device(vendor: 0x0781, product: 0x5581, usb: 0x0320, packetSize: 9),
            configurations: [
                configuration(
                    value: 1,
                    interfaces: [
                        (0, 0, 0x08, [(0x81, 2, 1024), (0x02, 2, 1024)])
                    ])
            ])
    }

    // A full-speed security key: a HID interface with interrupt endpoints, and a CCID one with alternate setting 1.
    public static func securityKey() -> FakeUSBHostConnection {
        FakeUSBHostConnection(
            speed: .full,
            device: device(vendor: 0x1050, product: 0x0407, usb: 0x0200, packetSize: 64),
            configurations: [
                configuration(
                    value: 1,
                    interfaces: [
                        (0, 0, 0x03, [(0x81, 3, 64), (0x01, 3, 64)]),
                        (1, 0, 0x0B, []),
                        (1, 1, 0x0B, [(0x82, 2, 64), (0x02, 2, 64)]),
                    ])
            ])
    }

    // A high-speed device whose first configuration is a drive's and whose second a CDC network adapter's, as some
    // modems have: macOS reports the first.
    public static func driveAndModem() -> FakeUSBHostConnection {
        FakeUSBHostConnection(
            speed: .high,
            device: device(vendor: 0x1234, product: 0x0002, usb: 0x0200, packetSize: 64, configurations: 2),
            configurations: [
                configuration(value: 1, interfaces: [(0, 0, 0x08, [(0x81, 2, 512), (0x02, 2, 512)])]),
                configuration(
                    value: 2,
                    interfaces: [(0, 0, 0x02, [(0x83, 3, 16)]), (1, 0, 0x0A, [(0x81, 2, 512), (0x02, 2, 512)])]),
            ])
    }

    // A full-speed Bluetooth adapter as the specification lays one out (Core 5.4, Vol 4, Part B, 2.1.1): HCI events on
    // interrupt 0x81 and ACL data on bulk 0x82 and 0x02 in interface 0, and voice on isochronous 0x83 and 0x03 in
    // interface 1, whose alternate setting 0 reserves no bandwidth and whose others carry 9, 17 and 25 bytes.
    public static func bluetoothAdapter() -> FakeUSBHostConnection {
        FakeUSBHostConnection(
            speed: .full,
            device: device(vendor: 0x0A12, product: 0x0001, usb: 0x0200, packetSize: 64, deviceClass: 0xE0),
            configurations: [
                configuration(
                    value: 1,
                    interfaces: [
                        (0, 0, 0xE0, [(0x81, 3, 16), (0x82, 2, 64), (0x02, 2, 64)]),
                        (1, 0, 0xE0, [(0x83, 1, 0), (0x03, 1, 0)]),
                        (1, 1, 0xE0, [(0x83, 1, 9), (0x03, 1, 9)]),
                        (1, 2, 0xE0, [(0x83, 1, 17), (0x03, 1, 17)]),
                        (1, 3, 0xE0, [(0x83, 1, 25), (0x03, 1, 25)]),
                    ])
            ])
    }

    // A high-speed UVC camera: VideoControl's interrupt 0x83, and VideoStreaming's isochronous 0x81 in alternate
    // setting 1, two transactions of 960 bytes a microframe.
    public static func webcam() -> FakeUSBHostConnection {
        FakeUSBHostConnection(
            speed: .high,
            device: device(vendor: 0x046D, product: 0x082D, usb: 0x0200, packetSize: 64, deviceClass: 0xEF),
            configurations: [
                configuration(
                    value: 1,
                    interfaces: [
                        (0, 0, 0x0E, [(0x83, 3, 64)]),
                        (1, 0, 0x0E, []),
                        (1, 1, 0x0E, [(0x81, 5, 0x0BC0)]),
                    ])
            ])
    }

    public static func device(
        vendor: UInt16, product: UInt16, usb: UInt16, packetSize: UInt8, configurations: UInt8 = 1,
        deviceClass: UInt8 = 0
    ) -> Data {
        Data([
            18, 1, UInt8(usb & 0xFF), UInt8(usb >> 8), deviceClass, 0, 0, packetSize, UInt8(vendor & 0xFF),
            UInt8(vendor >> 8),
            UInt8(product & 0xFF), UInt8(product >> 8), 0x00, 0x01, 1, 2, 3, configurations,
        ])
    }

    // Interfaces as (number, alternate, class, endpoints), each endpoint as (address, attributes, packet size).
    public static func configuration(
        value: UInt8, interfaces: [(UInt8, UInt8, UInt8, [(UInt8, UInt8, UInt16)])]
    ) -> Data {
        var body: [UInt8] = []
        for (number, alternate, interfaceClass, endpoints) in interfaces {
            body += [9, 4, number, alternate, UInt8(endpoints.count), interfaceClass, 0, 0, 0]
            for (address, attributes, size) in endpoints {
                body += [7, 5, address, attributes, UInt8(size & 0xFF), UInt8(size >> 8), 1]
            }
        }
        let numbers = Set(interfaces.map(\.0))
        let total = 9 + body.count
        return Data(
            [9, 2, UInt8(total & 0xFF), UInt8(total >> 8), UInt8(numbers.count), value, 0, 0x80, 50] + body)
    }
}
