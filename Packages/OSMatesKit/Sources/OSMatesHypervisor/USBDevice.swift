import Foundation

// A setup packet (USB 2.0, 9.3).
struct USBSetup: Equatable {
    var requestType: UInt8
    var request: UInt8
    var value: UInt16
    var index: UInt16
    var length: UInt16

    init(requestType: UInt8, request: UInt8, value: UInt16 = 0, index: UInt16 = 0, length: UInt16 = 0) {
        self.requestType = requestType
        self.request = request
        self.value = value
        self.index = index
        self.length = length
    }

    init(packet: UInt64) {
        requestType = UInt8(truncatingIfNeeded: packet)
        request = UInt8(truncatingIfNeeded: packet >> 8)
        value = UInt16(truncatingIfNeeded: packet >> 16)
        index = UInt16(truncatingIfNeeded: packet >> 32)
        length = UInt16(truncatingIfNeeded: packet >> 48)
    }

    var isIn: Bool { requestType & 0x80 != 0 }
}

// The controller calls these with its lock held, so they never call back into it.
protocol USBDevice: AnyObject, Sendable {
    // The protocol speed ID of the port the device is on (xHCI 1.2, 7.2.2.1.1).
    var speed: UInt32 { get }
    // Called when the device has something for an IN endpoint the controller found it had nothing for.
    func connect(wake: @escaping @Sendable () -> Void)
    func reset()
    // The data for a control transfer: what the device sends for an IN request, empty for an OUT one; nil stalls.
    func control(_ setup: USBSetup, data: Data) -> Data?
    // The next packet for an interrupt IN endpoint, or nil when the device has none yet.
    func interruptIn(endpoint: Int) -> Data?
}

// A HID device with one interrupt IN endpoint and nothing else to configure (USB 2.0 chapter 9, HID 1.11).
final class USBHIDDevice: USBDevice, @unchecked Sendable {
    // `state` and `wake` are guarded by `lock`.
    struct Profile {
        var product: UInt16
        var name: String
        var serial: String
        // Boot interface subclass and protocol (HID 1.11, 4.2 and 4.3): 1 and 1 for a keyboard.
        var subclass: UInt8
        var bootProtocol: UInt8
        var reportDescriptor: [UInt8]
        var reportLength: Int
    }

    private struct State {
        var configuration: UInt8 = 0
        var idle: UInt8 = 0
        // Report protocol (1) is the default (HID 1.11, 7.2.6).
        var reportProtocol: UInt8 = 1
        var halted = false
        var reports: [Data] = []
        var current: Data
        var output: Data = Data()
    }

    // pid.codes test IDs, for in-house testing only: a release needs IDs of its own (ADR-0020).
    static let vendor: UInt16 = 0x1209
    // Reports the guest has not read yet; a device nobody polls loses what comes after them.
    static let queueLimit = 1024
    let speed: UInt32 = 1
    let profile: Profile
    private let lock = NSLock()
    private var state: State
    private var wake: (@Sendable () -> Void)?

    init(_ profile: Profile) {
        self.profile = profile
        state = State(current: Data(count: profile.reportLength))
    }

    func connect(wake: @escaping @Sendable () -> Void) {
        lock.withLock { self.wake = wake }
    }

    func reset() {
        lock.withLock { state = State(current: Data(count: profile.reportLength)) }
    }

    // Queues an input report while the device is configured, as a device only reports then.
    func send(_ report: Data) {
        let wake: (@Sendable () -> Void)? = lock.withLock {
            state.current = report
            guard state.configuration != 0, state.reports.count < Self.queueLimit else { return nil }
            state.reports.append(report)
            return self.wake
        }
        wake?()
    }

    // The last output report, such as the keyboard's LEDs.
    var output: Data {
        lock.withLock { state.output }
    }

    func interruptIn(endpoint: Int) -> Data? {
        lock.withLock {
            guard endpoint == 1, state.configuration != 0, !state.halted, !state.reports.isEmpty else { return nil }
            return state.reports.removeFirst()
        }
    }

    func control(_ setup: USBSetup, data: Data) -> Data? {
        lock.withLock {
            let reply = handle(setup, data: data)
            return reply.map { setup.isIn ? Data($0.prefix(Int(setup.length))) : Data() }
        }
    }

    private func handle(_ setup: USBSetup, data: Data) -> Data? {
        switch (setup.requestType, setup.request) {
        case (0x80, 0x00): return Data([0, 0])
        case (0x81, 0x00): return Data([0, 0])
        case (0x82, 0x00): return Data([state.halted ? 1 : 0, 0])
        // Clearing and setting the endpoint halt feature.
        case (0x02, 0x01) where setup.value == 0:
            state.halted = false
            return Data()
        case (0x02, 0x03) where setup.value == 0:
            state.halted = true
            return Data()
        case (0x00, 0x05): return Data()
        case (0x80, 0x06): return descriptor(type: UInt8(setup.value >> 8), index: UInt8(setup.value & 0xFF))
        case (0x81, 0x06):
            switch setup.value >> 8 {
            case 0x21: return Data(hidDescriptor)
            case 0x22: return Data(profile.reportDescriptor)
            default: return nil
            }
        case (0x80, 0x08): return Data([state.configuration])
        case (0x00, 0x09) where setup.value <= 1:
            state.configuration = UInt8(setup.value)
            state.halted = false
            return Data()
        case (0x81, 0x0A): return Data([0])
        case (0x01, 0x0B) where setup.value == 0: return Data()
        // HID class requests (HID 1.11, 7.2).
        case (0xA1, 0x01): return state.current
        case (0x21, 0x09):
            state.output = data
            return Data()
        case (0xA1, 0x02): return Data([state.idle])
        case (0x21, 0x0A):
            state.idle = UInt8(setup.value >> 8)
            return Data()
        case (0xA1, 0x03): return Data([state.reportProtocol])
        case (0x21, 0x0B) where profile.bootProtocol != 0 && setup.value <= 1:
            state.reportProtocol = UInt8(setup.value)
            return Data()
        default:
            return nil
        }
    }

    // MARK: - Descriptors

    private func descriptor(type: UInt8, index: UInt8) -> Data? {
        switch type {
        case 1: Data(deviceDescriptor)
        case 2 where index == 0: Data(configurationDescriptor)
        case 3: stringDescriptor(index)
        default: nil
        }
    }

    // A full-speed device with an 8-byte control endpoint, one configuration and three strings.
    private var deviceDescriptor: [UInt8] {
        [18, 1] + le(0x0200) + [0, 0, 0, 8] + le(Self.vendor) + le(profile.product) + le(0x0100) + [1, 2, 3, 1]
    }

    private var hidDescriptor: [UInt8] {
        [9, 0x21] + le(0x0111) + [0, 1, 0x22] + le(UInt16(profile.reportDescriptor.count))
    }

    // Bus powered without remote wakeup, 100 mA; one interface with an interrupt IN endpoint polled every 1 ms.
    private var configurationDescriptor: [UInt8] {
        let interface: [UInt8] = [9, 4, 0, 0, 1, 3, profile.subclass, profile.bootProtocol, 0]
        let endpoint: [UInt8] = [7, 5, 0x81, 3] + le(8) + [1]
        let total = UInt16(9 + interface.count + hidDescriptor.count + endpoint.count)
        return [9, 2] + le(total) + [1, 1, 0, 0x80, 50] + interface + hidDescriptor + endpoint
    }

    private func stringDescriptor(_ index: UInt8) -> Data? {
        let text: String
        switch index {
        case 0: return Data([4, 3] + le(0x0409))
        case 1: text = "OSMates"
        case 2: text = profile.name
        case 3: text = profile.serial
        default: return nil
        }
        let units = text.utf16.flatMap { le($0) }
        return Data([UInt8(2 + units.count), 3] + units)
    }

    private func le(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8(value >> 8)]
    }
}
