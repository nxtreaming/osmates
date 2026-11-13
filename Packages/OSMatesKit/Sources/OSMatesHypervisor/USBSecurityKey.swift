import Foundation
import OSMatesApplication
import os

// The machine's FIDO2 security key: a full-speed HID device with the FIDO usage page, an interrupt OUT and IN endpoint
// of 64 bytes each, whose reports carry CTAPHID (CTAP 2.1, 11.2.8). The link speaks CTAPHID off the controller's
// lock and sends its reports back here (ADR-0199). @unchecked Sendable: `lock` guards `state` and `wake`.
final class USBSecurityKey: USBBuiltInDevice, @unchecked Sendable {
    static let reportLength = 64
    static let outEndpoint: UInt8 = 0x01
    static let inEndpoint: UInt8 = 0x81
    private static let endpoints: Set<UInt8> = [outEndpoint, inEndpoint]
    // A response of 7609 bytes is 129 reports, and keepalives come every 100 ms for 30 s at most.
    static let queueLimit = 1024
    static let product = "OSMates Security Key"
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    // 11.2.8.2: usage page 0xF1D0, usage CTAPHID, a 64-byte input report (usage 0x20) and output report (0x21).
    static let reportDescriptor: [UInt8] = [
        0x06, 0xD0, 0xF1, 0x09, 0x01, 0xA1, 0x01,
        0x09, 0x20, 0x15, 0x00, 0x26, 0xFF, 0x00, 0x75, 0x08, 0x95, 0x40, 0x81, 0x02,
        0x09, 0x21, 0x15, 0x00, 0x26, 0xFF, 0x00, 0x75, 0x08, 0x95, 0x40, 0x91, 0x02,
        0xC0,
    ]

    private struct State {
        var standard = USBStandardRequests()
        var idle: UInt8 = 0
        var reports: [Data] = []
        var suspended = false
        var toldLost = false
    }

    let speed = USBSpeed.full
    private let link: any SecurityKeyLink
    private let serial: String
    private let lock = NSLock()
    private var state = State()
    private var wake: (@Sendable () -> Void)?

    init(link: any SecurityKeyLink, serial: String) {
        self.link = link
        self.serial = serial
        link.connect { [weak self] report in self?.queue(report) }
    }

    func connect(wake: @escaping @Sendable () -> Void) {
        lock.withLock { self.wake = wake }
    }

    // A bus reset ends the key's transactions and channels; its passkeys stay.
    func reset() {
        lock.withLock { state = State() }
        link.reset()
    }

    func stop() {
        link.stop()
    }

    func setSuspended(_ isSuspended: Bool) {
        lock.withLock { state.suspended = isSuspended }
    }

    var hasInput: Bool {
        lock.withLock { state.standard.configuration != 0 && !state.reports.isEmpty }
    }

    // A report from the link, which the guest reads on the IN endpoint; a device nobody configured sends nothing.
    private func queue(_ report: Data) {
        let (wake, lost): ((@Sendable () -> Void)?, Bool) = lock.withLock {
            guard state.standard.configuration != 0 else { return (nil, false) }
            guard state.reports.count < Self.queueLimit else {
                defer { state.toldLost = true }
                return (nil, !state.toldLost)
            }
            state.reports.append(report)
            return (self.wake, false)
        }
        if lost {
            Self.logger.notice("The security key's reports are lost; the guest reads none of those that wait")
        }
        wake?()
    }

    func transferIn(endpoint: Int, length: Int) -> USBTransfer {
        lock.withLock {
            guard endpoint == 1, state.standard.configuration != 0 else { return .pending }
            guard !state.standard.halted.contains(Self.inEndpoint) else { return .stalled }
            guard !state.reports.isEmpty else { return .pending }
            state.toldLost = false
            return .completed(state.reports.removeFirst())
        }
    }

    // Each 64 bytes of the transfer is one output report.
    func transferOut(endpoint: Int, data: Data) -> USBTransfer {
        let refused: USBTransfer? = lock.withLock {
            guard endpoint == 1 else { return .stalled }
            guard state.standard.configuration != 0 else { return .pending }
            return state.standard.halted.contains(Self.outEndpoint) ? .stalled : nil
        }
        if let refused { return refused }
        for start in stride(from: data.startIndex, to: data.endIndex, by: Self.reportLength) {
            link.receive(Data(data[start..<min(start + Self.reportLength, data.endIndex)]))
        }
        return .completed(Data())
    }

    func control(_ setup: USBSetup, data: Data) -> Data? {
        let (reply, report): (Data?, Data?) = lock.withLock {
            switch state.standard.handle(setup, endpoints: Self.endpoints) {
            case .data(let reply): return (reply, nil)
            case .stall: return (nil, nil)
            case .unhandled: break
            }
            switch (setup.requestType, setup.request) {
            case (0x80, 0x06):
                return (Self.descriptor(type: UInt8(setup.value >> 8), index: UInt8(setup.value & 0xFF), serial), nil)
            case (0x81, 0x06) where setup.index == 0:
                switch setup.value >> 8 {
                case 0x21: return (Data(Self.hidDescriptor), nil)
                case 0x22: return (Data(Self.reportDescriptor), nil)
                default: return (nil, nil)
                }
            // HID 1.11, 7.2: GET_REPORT has no report to give between transactions; SET_REPORT's output report goes
            // to the link as one from the OUT endpoint would.
            case (0x21, 0x09) where setup.value >> 8 == 2 && setup.value & 0xFF == 0:
                guard state.standard.configuration != 0, data.count == Self.reportLength else { return (nil, nil) }
                return (Data(), data)
            case (0xA1, 0x02): return (Data([state.idle]), nil)
            case (0x21, 0x0A):
                state.idle = UInt8(setup.value >> 8)
                return (Data(), nil)
            default: return (nil, nil)
            }
        }
        if let report {
            link.receive(report)
        }
        return reply.map { setup.isIn ? Data($0.prefix(Int(setup.length))) : Data() }
    }

    // MARK: - Saved state (ADR-0064)

    // A transaction does not outlive a save: the restored key starts without channels, which the guest's platform
    // makes again (CTAP 2.1, 11.2.5.1).
    struct SavedState: Codable, Equatable, Sendable {
        var standard: USBStandardRequests.SavedState
        var idle: UInt8
        var suspended: Bool
    }

    func capture() throws -> DeviceState {
        lock.withLock {
            .securityKey(SavedState(standard: state.standard.saved, idle: state.idle, suspended: state.suspended))
        }
    }

    func restore(_ saved: DeviceState) throws {
        guard case .securityKey(let saved) = saved else { throw DeviceState.mismatch("the security key", saved) }
        var restored = State()
        try restored.standard.restore(saved.standard, endpoints: Self.endpoints, device: "the security key")
        restored.idle = saved.idle
        restored.suspended = saved.suspended
        lock.withLock { state = restored }
        link.reset()
    }

    // MARK: - Descriptors (USB 2.0, 9.6; HID 1.11, 6.2)

    static func descriptor(type: UInt8, index: UInt8, _ serial: String) -> Data? {
        switch type {
        case 1: Data(deviceDescriptor)
        case 2 where index == 0: Data(configurationDescriptor)
        case 3: USBDescriptor.string(index, of: [USBDescriptor.manufacturer, product, serial])
        default: nil
        }
    }

    // A full-speed device with a 64-byte control endpoint, one configuration and three strings.
    static let deviceDescriptor: [UInt8] =
        [18, 1] + USBDescriptor.le(0x0200) + [0, 0, 0, 64] + USBDescriptor.le(DeviceIdentifiers.securityKey.vendor)
        + USBDescriptor.le(DeviceIdentifiers.securityKey.product) + USBDescriptor.le(0x0100) + [1, 2, 3, 1]

    static let hidDescriptor: [UInt8] =
        [9, 0x21] + USBDescriptor.le(0x0111) + [0, 1, 0x22] + USBDescriptor.le(UInt16(reportDescriptor.count))

    // Bus powered, 100 mA, without remote wakeup; one HID interface with no subclass or protocol, and its endpoints
    // polled every 5 ms (11.2.8.1).
    static let configurationDescriptor: [UInt8] = {
        let length = USBDescriptor.le(UInt16(USBSecurityKey.reportLength))
        let interface: [UInt8] = [9, 4, 0, 0, 2, 3, 0, 0, 0]
        let out: [UInt8] = [7, 5, USBSecurityKey.outEndpoint, 3] + length + [5]
        let input: [UInt8] = [7, 5, USBSecurityKey.inEndpoint, 3] + length + [5]
        let hid = USBSecurityKey.hidDescriptor
        let total = UInt16(9 + interface.count + hid.count + out.count + input.count)
        return [9, 2] + USBDescriptor.le(total) + [1, 1, 0, 0x80, 50] + interface + hid + out + input
    }()
}
