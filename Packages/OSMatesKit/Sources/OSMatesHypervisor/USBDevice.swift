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

// What a device does with a transfer: a control transfer, or one on a bulk or interrupt endpoint.
enum USBTransfer: Equatable {
    // What it sends for an IN transfer, which ends there when that is less than asked; empty for an OUT one it took.
    case completed(Data)
    // NAK: it is not ready, and the transfer waits.
    case pending
    case stalled
    // The bus failed it, as for a device of the Mac's that left or babbled (ADR-0192).
    case failed(USBTransferFailure)
}

enum USBTransferFailure: Equatable {
    // The device sent more than the transfer had room for.
    case babble
    // The device did not answer.
    case transaction
}

// The controller calls these with its lock held, so they never call back into it. A device saves and restores its own
// state, which its controller's carries (ADR-0064).
protocol USBDevice: AnyObject, Sendable, StatefulDevice {
    // The protocol speed ID of the port the device is on (xHCI 1.2, 7.2.2.1.1).
    var speed: UInt32 { get }
    // Called when the device has something for an IN endpoint the controller found it had nothing for.
    func connect(wake: @escaping @Sendable () -> Void)
    func reset()
    // A control transfer: what the device sends for an IN request, empty for an OUT one. A pending one comes again
    // with the same setup and data once the device woke its port.
    func controlTransfer(_ setup: USBSetup, data: Data) -> USBTransfer
    // An IN transfer of `length` bytes at most on the endpoint with this number.
    func transferIn(endpoint: Int, length: Int) -> USBTransfer
    // An OUT transfer, or the next part of one that the controller hands over in pieces.
    func transferOut(endpoint: Int, data: Data) -> USBTransfer
    // DEVICE_REMOTE_WAKEUP as the guest set it (USB 2.0, 9.4.5).
    var isRemoteWakeupEnabled: Bool { get }
    // Input waits for the guest, which a suspended device may wake its port for.
    var hasInput: Bool { get }
    // Its port went into U3 or left it; a suspended device keeps its address and configuration (USB 2.0, 9.1.1.6).
    func setSuspended(_ isSuspended: Bool)
    // The controller stopped, without its lock held: a device's work off the vCPU threads ends.
    func stop()
}

// OSMates' own devices, which answer each request at once.
protocol USBBuiltInDevice: USBDevice {
    // What the device sends for an IN request, empty for an OUT one; nil stalls.
    func control(_ setup: USBSetup, data: Data) -> Data?
}

extension USBBuiltInDevice {
    func controlTransfer(_ setup: USBSetup, data: Data) -> USBTransfer {
        control(setup, data: data).map { .completed($0) } ?? .stalled
    }
}

extension USBDevice {
    var isRemoteWakeupEnabled: Bool { false }
    var hasInput: Bool { false }
    func setSuspended(_ isSuspended: Bool) {}
    func stop() {}
}

// A device with isochronous endpoints, whose data moves at the times the controller's schedule gives (ADR-0099). The
// controller calls these with its lock held, but for `prepare`.
protocol USBIsochronousDevice: USBDevice {
    // The isochronous endpoints of the current alternate settings, by address, with each one's interval and packet
    // size from its descriptor. Only these take isochronous transfers.
    func isochronousEndpoints() -> [UInt8: USBIsochronousEndpoint]
    // On the scheduler's thread before it moves data, without the controller's lock: work that may wait.
    func prepare()
    // One packet for an OUT endpoint, or from an IN one, which `maximum` bytes are room for.
    func isochronousOut(endpoint: UInt8, data: Data) -> USBIsochronousResult
    func isochronousIn(endpoint: UInt8, maximum: Int) -> USBIsochronousResult
    // Transfers the controller skipped on an endpoint because their time had passed.
    func missedService(endpoint: UInt8, count: Int)
}

struct USBIsochronousEndpoint: Equatable {
    // In microframes.
    var interval: Int
    // Bytes a service interval at most.
    var packetSize: Int
}

// What became of one isochronous packet at its TD's time (ADR-0099, ADR-0208).
enum USBIsochronousResult: Equatable {
    // What an IN endpoint sent, which may be more than the TD has room for; empty for an OUT packet the device took.
    case moved(Data)
    // The device had no packet for the TD's interval, or no room for its packet: Missed Service.
    case missed
    // The bus failed the packet: USB Transaction Error, and the endpoint goes on.
    case failed
}

enum USBSpeed {
    static let full: UInt32 = 1
    static let high: UInt32 = 3
}

// The standard requests that every device answers alike (USB 2.0, 9.4), and the state they keep.
struct USBStandardRequests {
    var configuration: UInt8 = 0
    // The addresses of the endpoints whose halt feature is set.
    var halted: Set<UInt8> = []
    var isRemoteWakeupEnabled = false
    // The configuration declares remote wakeup; without it the feature stalls (USB 2.0, 9.4.9).
    let canWake: Bool
    // How many alternate settings each interface of the configuration has, and the one each has now (USB 2.0, 9.6.5).
    let alternateCounts: [UInt8]
    private(set) var alternates: [UInt8]

    init(canWake: Bool = false, alternateCounts: [UInt8] = [1]) {
        self.canWake = canWake
        self.alternateCounts = alternateCounts
        alternates = Array(repeating: 0, count: alternateCounts.count)
    }

    enum Reply {
        case data(Data)
        case stall
        // Not one of these requests: the device's own.
        case unhandled
    }

    struct SavedState: Codable, Equatable, Sendable {
        var configuration: UInt8
        var halted: [UInt8]
        var isRemoteWakeupEnabled: Bool
        var alternates: [UInt8]
    }

    var saved: SavedState {
        SavedState(
            configuration: configuration, halted: halted.sorted(), isRemoteWakeupEnabled: isRemoteWakeupEnabled,
            alternates: alternates)
    }

    // What the requests could have set: the one configuration, halts of the device's endpoints, remote wakeup only
    // where the configuration declares it, and alternate settings the interfaces have, none before configuration.
    mutating func restore(_ saved: SavedState, endpoints: Set<UInt8>, device: String) throws {
        guard saved.configuration <= 1, Set(saved.halted).isSubset(of: endpoints),
            !saved.isRemoteWakeupEnabled || canWake, saved.alternates.count == alternateCounts.count,
            zip(saved.alternates, alternateCounts).allSatisfy({ $0 < $1 }),
            saved.configuration == 1 || saved.alternates.allSatisfy({ $0 == 0 })
        else { throw DeviceState.invalid(device, "has standard requests' state it cannot have") }
        configuration = saved.configuration
        halted = Set(saved.halted)
        isRemoteWakeupEnabled = saved.isRemoteWakeupEnabled
        alternates = saved.alternates
    }

    // `endpoints` are the addresses of the endpoints of the device's one configuration.
    mutating func handle(_ setup: USBSetup, endpoints: Set<UInt8>) -> Reply {
        let endpoint = UInt8(truncatingIfNeeded: setup.index)
        let interface = Int(setup.index & 0xFF)
        switch (setup.requestType, setup.request) {
        case (0x80, 0x00):
            return .data(Data([isRemoteWakeupEnabled ? 0x02 : 0, 0]))
        case (0x81, 0x00):
            return .data(Data([0, 0]))
        case (0x82, 0x00):
            guard endpoints.contains(endpoint) else { return .stall }
            return .data(Data([halted.contains(endpoint) ? 1 : 0, 0]))
        // Clearing and setting the endpoint halt feature.
        case (0x02, 0x01) where setup.value == 0:
            guard endpoints.contains(endpoint) else { return .stall }
            halted.remove(endpoint)
            return .data(Data())
        case (0x02, 0x03) where setup.value == 0:
            guard endpoints.contains(endpoint) else { return .stall }
            halted.insert(endpoint)
            return .data(Data())
        // Clearing and setting DEVICE_REMOTE_WAKEUP; any other feature of the device, such as TEST_MODE, stalls.
        case (0x00, 0x01), (0x00, 0x03):
            guard setup.value == 1, canWake else { return .stall }
            isRemoteWakeupEnabled = setup.request == 0x03
            return .data(Data())
        case (0x00, 0x05):
            return .data(Data())
        case (0x80, 0x08):
            return .data(Data([configuration]))
        case (0x00, 0x09):
            guard setup.value <= 1 else { return .stall }
            configuration = UInt8(setup.value)
            halted = []
            alternates = Array(repeating: 0, count: alternateCounts.count)
            return .data(Data())
        case (0x81, 0x0A):
            guard alternates.indices.contains(interface) else { return .stall }
            return .data(Data([alternates[interface]]))
        case (0x01, 0x0B):
            guard configuration != 0 || setup.value == 0, alternateCounts.indices.contains(interface),
                setup.value < alternateCounts[interface]
            else { return .stall }
            alternates[interface] = UInt8(setup.value)
            return .data(Data())
        default:
            return .unhandled
        }
    }
}

enum USBDescriptor {
    static let manufacturer = "OSMates"

    static func le(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8(value >> 8)]
    }

    static func le32(_ value: UInt32) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    // The language list for index 0, and the strings of the device in US English after it.
    static func string(_ index: UInt8, of strings: [String]) -> Data? {
        guard index > 0 else { return Data([4, 3] + le(0x0409)) }
        guard Int(index) <= strings.count else { return nil }
        let units = strings[Int(index) - 1].utf16.flatMap { le($0) }
        return Data([UInt8(2 + units.count), 3] + units)
    }
}
