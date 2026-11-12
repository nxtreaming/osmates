import Foundation
import os

// A HID device with one interrupt IN endpoint and nothing else to configure (USB 2.0 chapter 9, HID 1.11).
final class USBHIDDevice: USBBuiltInDevice, @unchecked Sendable {
    // `state` and `wake` are guarded by `lock`.
    struct Profile {
        var id: USBDeviceID
        var name: String
        var serial: String
        // Boot interface subclass and protocol (HID 1.11, 4.2 and 4.3): 1 and 1 for a keyboard.
        var subclass: UInt8
        var bootProtocol: UInt8
        var reportDescriptor: [UInt8]
        var reportLength: Int
        // The output report's, which SET_REPORT takes at most.
        var outputLength = 0
        // The ID that leads each input report, nil for a device without report IDs.
        var inputReportID: UInt8? = nil
        // Each feature report's value at power-on and reset, its ID first.
        var features: [UInt8: Data] = [:]
        // Bytes of the input report that carry motion or a wheel: relative, so 0 in a report the guest asks for.
        var relativeBytes: IndexSet = []
    }

    private struct State {
        var standard = USBStandardRequests(canWake: USBHIDDevice.attributes & 0x20 != 0)
        var idle: UInt8 = 0
        // Report protocol (1) is the default (HID 1.11, 7.2.6).
        var reportProtocol: UInt8 = 1
        var reports: [Data] = []
        // Reports the guest has taken, which input watches to tell that it still takes them, and when it took the last.
        var taken = 0
        var lastTaken: ContinuousClock.Instant?
        var current: Data
        var output: Data = Data()
        var features: [UInt8: Data]
        var suspended = false
        // Said that input waits for a guest that suspended the device without remote wakeup.
        var toldWaiting = false
        // Said that input is lost until the guest takes a report.
        var toldLost = false
    }

    // Reports the guest has not read yet; a device nobody polls loses what comes after them.
    static let queueLimit = 1024
    private static let reportEndpoint: UInt8 = 0x81
    // Bus powered with remote wakeup (USB 2.0, 9.6.3), as keyboards and mice are.
    private static let attributes: UInt8 = 0xA0
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")
    let speed = USBSpeed.full
    let profile: Profile
    private let lock = NSLock()
    private var state: State
    private var wake: (@Sendable () -> Void)?
    private let notice: @Sendable (String) -> Void

    init(_ profile: Profile, notice: (@Sendable (String) -> Void)? = nil) {
        self.profile = profile
        self.notice = notice ?? { Self.logger.notice("\($0, privacy: .public)") }
        state = State(current: Self.idle(profile), features: profile.features)
    }

    private static func idle(_ profile: Profile) -> Data {
        var report = Data(count: profile.reportLength)
        if let id = profile.inputReportID, !report.isEmpty {
            report[0] = id
        }
        return report
    }

    func connect(wake: @escaping @Sendable () -> Void) {
        lock.withLock { self.wake = wake }
    }

    func reset() {
        lock.withLock { state = State(current: Self.idle(profile), features: profile.features) }
    }

    // Queues an input report while the device is configured, as a device only reports then.
    func send(_ report: Data) {
        let (wake, line): ((@Sendable () -> Void)?, String?) = lock.withLock {
            state.current = still(report)
            guard state.standard.configuration != 0 else { return (nil, nil) }
            guard state.reports.count < Self.queueLimit else {
                defer { state.toldLost = true }
                return (nil, state.toldLost ? nil : "input lost; the guest takes none of the reports that wait")
            }
            state.reports.append(report)
            let waits = state.suspended && !state.standard.isRemoteWakeupEnabled && !state.toldWaiting
            state.toldWaiting = state.toldWaiting || waits
            return (self.wake, waits ? "input waits; the guest suspended it without remote wakeup" : nil)
        }
        if let line {
            notice("\(profile.name): \(line)")
        }
        wake?()
    }

    // The guest reads `report` next, in place of every report it has yet to read: a report holds the device's whole
    // state, so the last stands for those before it. Sent only when one waits or the state changes (ADR-0085).
    func replaceUnread(with report: Data) {
        let wake: (@Sendable () -> Void)? = lock.withLock {
            guard state.standard.configuration != 0, !state.reports.isEmpty || state.current != still(report) else {
                state.current = still(report)
                return nil
            }
            state.current = still(report)
            state.reports = [report]
            return self.wake
        }
        wake?()
    }

    // The report with its motion and wheel at 0, as the device stands between reports.
    private func still(_ report: Data) -> Data {
        var report = report
        for index in profile.relativeBytes where index < report.count {
            report[report.startIndex + index] = 0
        }
        return report
    }

    // The feature report of `id` as the guest last set it, ID first.
    func feature(_ id: UInt8) -> Data? {
        lock.withLock { state.features[id] }
    }

    var isRemoteWakeupEnabled: Bool {
        lock.withLock { state.standard.isRemoteWakeupEnabled }
    }

    var hasInput: Bool {
        lock.withLock { state.standard.configuration != 0 && !state.reports.isEmpty }
    }

    var backlog: (waiting: Int, taken: Int) {
        lock.withLock { (state.standard.configuration != 0 ? state.reports.count : 0, state.taken) }
    }

    var lastTaken: ContinuousClock.Instant? {
        lock.withLock { state.lastTaken }
    }

    // Taken from since its reset and not suspended: a guest that stops taking its reports then is held or busy, not
    // without a driver (ADR-0066).
    var isRead: Bool {
        lock.withLock { state.lastTaken != nil && !state.suspended }
    }

    // Suspended with input and remote wakeup on, so its port is about to resume.
    var isWaking: Bool {
        lock.withLock { state.suspended && state.standard.isRemoteWakeupEnabled && !state.reports.isEmpty }
    }

    func setSuspended(_ isSuspended: Bool) {
        lock.withLock {
            state.suspended = isSuspended
            state.toldWaiting = false
        }
    }

    // MARK: - Saved state (ADR-0064)

    // The reports that wait for the guest are kept, so that a restored guest takes what was typed before the save.
    struct SavedState: Codable, Equatable, Sendable {
        var standard: USBStandardRequests.SavedState
        var idle: UInt8
        var reportProtocol: UInt8
        var reports: [Data]
        var current: Data
        var output: Data
        var features: [UInt8: Data]
        var suspended: Bool
        var wasRead: Bool
    }

    func capture() -> DeviceState {
        lock.withLock {
            .hid(
                SavedState(
                    standard: state.standard.saved, idle: state.idle, reportProtocol: state.reportProtocol,
                    reports: state.reports, current: state.current, output: state.output, features: state.features,
                    suspended: state.suspended, wasRead: state.lastTaken != nil))
        }
    }

    func restore(_ saved: DeviceState) throws {
        guard case .hid(let saved) = saved else { throw DeviceState.mismatch(profile.name, saved) }
        guard saved.reports.count <= Self.queueLimit, saved.reports.allSatisfy({ $0.count == profile.reportLength }),
            saved.current.count == profile.reportLength, saved.output.count <= profile.outputLength,
            saved.reportProtocol == 1 || saved.reportProtocol == 0 && profile.bootProtocol != 0,
            Set(saved.features.keys) == Set(profile.features.keys),
            saved.features.allSatisfy({ id, report in
                report.count == profile.features[id]?.count && report.first == id
            })
        else { throw DeviceState.invalid(profile.name, "has reports of another length or protocol") }
        try lock.withLock {
            var restored = State(current: saved.current, features: saved.features)
            try restored.standard.restore(saved.standard, endpoints: [Self.reportEndpoint], device: profile.name)
            restored.idle = saved.idle
            restored.reportProtocol = saved.reportProtocol
            restored.reports = saved.reports
            restored.output = saved.output
            restored.suspended = saved.suspended
            restored.lastTaken = saved.wasRead ? .now : nil
            state = restored
        }
    }

    var currentReport: Data {
        lock.withLock { state.current }
    }

    // The last output report, such as the keyboard's LEDs.
    var output: Data {
        lock.withLock { state.output }
    }

    func transferIn(endpoint: Int, length: Int) -> USBTransfer {
        lock.withLock {
            guard endpoint == 1, state.standard.configuration != 0 else { return .pending }
            guard !state.standard.halted.contains(Self.reportEndpoint) else { return .stalled }
            guard !state.reports.isEmpty else { return .pending }
            state.taken += 1
            state.lastTaken = .now
            state.toldLost = false
            return .completed(state.reports.removeFirst())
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
        // HID class requests (HID 1.11, 7.2); for reports, the high byte is the report type and the low byte the ID.
        case (0xA1, 0x01):
            let (type, id) = (setup.value >> 8, UInt8(setup.value & 0xFF))
            switch type {
            case 1 where id == profile.inputReportID ?? 0: return state.current
            case 3:
                let report = state.features[id]
                Self.logger.debug(
                    "\(self.profile.name, privacy: .public): feature get \(id) \(Self.hex(report), privacy: .public)")
                return report
            default: return nil
            }
        case (0x21, 0x09):
            let (type, id) = (setup.value >> 8, UInt8(setup.value & 0xFF))
            switch type {
            case 2 where data.count <= profile.outputLength:
                state.output = data
                return Data()
            case 3:
                Self.logger.debug(
                    "\(self.profile.name, privacy: .public): feature set \(id) \(Self.hex(data), privacy: .public)")
                guard let stored = state.features[id], data.count == stored.count, data.first == id else { return nil }
                state.features[id] = data
                return Data()
            default: return nil
            }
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

    private static func hex(_ data: Data?) -> String {
        data.map { $0.map { String(format: "%02x", $0) }.joined(separator: " ") } ?? "none"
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
        [18, 1] + USBDescriptor.le(0x0200) + [0, 0, 0, 8] + USBDescriptor.le(profile.id.vendor)
            + USBDescriptor.le(profile.id.product) + USBDescriptor.le(0x0100) + [1, 2, 3, 1]
    }

    private var hidDescriptor: [UInt8] {
        [9, 0x21] + USBDescriptor.le(0x0111) + [0, 1, 0x22]
            + USBDescriptor.le(UInt16(profile.reportDescriptor.count))
    }

    // Bus powered with remote wakeup, 100 mA; one interface with an interrupt IN endpoint polled every 1 ms.
    private var configurationDescriptor: [UInt8] {
        let interface: [UInt8] = [9, 4, 0, 0, 1, 3, profile.subclass, profile.bootProtocol, 0]
        let endpoint: [UInt8] = [7, 5, Self.reportEndpoint, 3] + USBDescriptor.le(8) + [1]
        let total = UInt16(9 + interface.count + hidDescriptor.count + endpoint.count)
        return [9, 2] + USBDescriptor.le(total) + [1, 1, 0, Self.attributes, 50] + interface + hidDescriptor + endpoint
    }
}
