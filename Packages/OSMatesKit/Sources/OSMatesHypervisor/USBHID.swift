import Foundation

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
        var standard = USBStandardRequests()
        var idle: UInt8 = 0
        // Report protocol (1) is the default (HID 1.11, 7.2.6).
        var reportProtocol: UInt8 = 1
        var reports: [Data] = []
        var current: Data
        var output: Data = Data()
    }

    // Reports the guest has not read yet; a device nobody polls loses what comes after them.
    static let queueLimit = 1024
    private static let reportEndpoint: UInt8 = 0x81
    let speed = USBSpeed.full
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
            guard state.standard.configuration != 0, state.reports.count < Self.queueLimit else { return nil }
            state.reports.append(report)
            return self.wake
        }
        wake?()
    }

    // Whether the guest has taken every report, or is not set up to take any.
    var isDrained: Bool {
        lock.withLock { state.reports.isEmpty || state.standard.configuration == 0 }
    }

    // The last output report, such as the keyboard's LEDs.
    var output: Data {
        lock.withLock { state.output }
    }

    func transferIn(endpoint: Int, length: Int) -> USBTransfer {
        lock.withLock {
            guard endpoint == 1, state.standard.configuration != 0 else { return .pending }
            guard !state.standard.halted.contains(Self.reportEndpoint) else { return .stalled }
            return state.reports.isEmpty ? .pending : .completed(state.reports.removeFirst())
        }
    }

    func transferOut(endpoint: Int, data: Data) -> USBTransfer {
        .stalled
    }

    func control(_ setup: USBSetup, data: Data) -> Data? {
        lock.withLock {
            let reply = handle(setup, data: data)
            return reply.map { setup.isIn ? Data($0.prefix(Int(setup.length))) : Data() }
        }
    }

    private func handle(_ setup: USBSetup, data: Data) -> Data? {
        switch state.standard.handle(setup, endpoints: [Self.reportEndpoint]) {
        case .data(let reply): return reply
        case .stall: return nil
        case .unhandled: break
        }
        switch (setup.requestType, setup.request) {
        case (0x80, 0x06): return descriptor(type: UInt8(setup.value >> 8), index: UInt8(setup.value & 0xFF))
        case (0x81, 0x06):
            switch setup.value >> 8 {
            case 0x21: return Data(hidDescriptor)
            case 0x22: return Data(profile.reportDescriptor)
            default: return nil
            }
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
        case 3: USBDescriptor.string(index, of: [USBDescriptor.manufacturer, profile.name, profile.serial])
        default: nil
        }
    }

    // A full-speed device with an 8-byte control endpoint, one configuration and three strings.
    private var deviceDescriptor: [UInt8] {
        [18, 1] + USBDescriptor.le(0x0200) + [0, 0, 0, 8] + USBDescriptor.le(USBDescriptor.vendor)
            + USBDescriptor.le(profile.product) + USBDescriptor.le(0x0100) + [1, 2, 3, 1]
    }

    private var hidDescriptor: [UInt8] {
        [9, 0x21] + USBDescriptor.le(0x0111) + [0, 1, 0x22]
            + USBDescriptor.le(UInt16(profile.reportDescriptor.count))
    }

    // Bus powered without remote wakeup, 100 mA; one interface with an interrupt IN endpoint polled every 1 ms.
    private var configurationDescriptor: [UInt8] {
        let interface: [UInt8] = [9, 4, 0, 0, 1, 3, profile.subclass, profile.bootProtocol, 0]
        let endpoint: [UInt8] = [7, 5, Self.reportEndpoint, 3] + USBDescriptor.le(8) + [1]
        let total = UInt16(9 + interface.count + hidDescriptor.count + endpoint.count)
        return [9, 2] + USBDescriptor.le(total) + [1, 1, 0, 0x80, 50] + interface + hidDescriptor + endpoint
    }
}
