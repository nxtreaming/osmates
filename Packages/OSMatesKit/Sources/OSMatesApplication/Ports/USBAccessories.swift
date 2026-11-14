import Foundation
import OSMatesDomain

// The USB devices macOS gives OSMates in its Virtual Machine Accessories menu, which the worker follows while its
// machine runs. No app can ask for a device: the person chooses it in that menu (ADR-0191).
public protocol USBAccessories: Sendable {
    // The devices given now, as the first event, then each change, until the stream's consumer ends. A second follower
    // of the same source is refused with `unavailable`.
    func follow() -> AsyncStream<USBAccessoryEvent>
}

public enum USBAccessoryEvent: Sendable, Equatable {
    case listed([HostUSBDevice])
    case connected(HostUSBDevice)
    case disconnected(registryID: UInt64)
    // macOS refused to tell OSMates of its devices, for this reason, as without the app's entitlement.
    case unavailable(String)
}

// What an engine's attach of a device failed with, worded for the device's name (ADR-0191).
public enum USBAttachFailure: Error, Hashable, Sendable, Codable {
    // Another machine or app has the device.
    case inUse
    // The device left, or macOS took it back, before it went in.
    case gone
    // macOS has the device in a state it cannot be handed over in, as while it resets.
    case notReady
    // The machine already has it.
    case alreadyAttached
    // The framework refused it, with its own reason.
    case refused(String)

    public var reason: String {
        switch self {
        case .inUse: "another machine or app is using it: detach it there, or quit that app, first"
        case .gone: "it was unplugged, or macOS took it back, before it went in"
        case .notReady: "macOS has it in a state it cannot be handed over in: unplug it and plug it in again"
        case .alreadyAttached: "the machine has it already"
        case .refused(let reason): reason
        }
    }
}

extension USBAttachFailure: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case inUse, gone, notReady, alreadyAttached, refused
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .inUse: .inUse
        case .gone: .gone
        case .notReady: .notReady
        case .alreadyAttached: .alreadyAttached
        case .refused: .refused
        }
    }

    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .inUse: self = .inUse
        case .gone: self = .gone
        case .notReady: self = .notReady
        case .alreadyAttached: self = .alreadyAttached
        case .refused: self = .refused(try coded.value("reason"))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .inUse, .gone, .notReady, .alreadyAttached:
            try CaseEncoder.name(encodedCase, to: encoder)
        case .refused(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        }
    }
}

// A USB device of the Mac that this process opened for itself, which the engine of OSMates' own passes through: the
// descriptors the Mac read, its default control endpoint, its configuration and its interfaces' pipes (ADR-0192).
// Calls that throw wait on the device, so the engine makes them off its vCPUs. A completion runs once, later, on a
// queue of the connection's own, never inside the call that started it.
public protocol USBHostConnection: AnyObject, Sendable {
    // How the Mac's bus runs the device.
    var speed: USBConnectionSpeed { get }
    // The device descriptor as the Mac read it.
    var deviceDescriptor: Data { get }
    // The descriptor set of the configuration at that index, whole; nil where the device has none.
    func configurationDescriptor(at index: UInt8) -> Data?
    // A request on the default control endpoint: what an IN request read, at most its length, or nothing for an OUT
    // request, whose data stage is `data`.
    func request(
        _ request: USBDeviceRequest, data: Data,
        completion: @escaping @Sendable (Result<Data, USBHostFailure>) -> Void)
    // SET_CONFIGURATION through the Mac's stack, which matches none of the Mac's drivers to the interfaces; 0 leaves
    // the device unconfigured.
    func configure(_ value: UInt8) throws(USBHostFailure)
    // An interface of the current configuration in its alternate setting 0, `notReady` while the Mac sets it up.
    func openInterface(_ number: UInt8) throws(USBHostFailure) -> any USBHostInterface
    // Called once, on the connection's queue, when the device leaves the Mac.
    func onRemoval(_ removed: @escaping @Sendable () -> Void)
    // The Mac controller's frame now, by which isochronous transfers are scheduled; nil when the Mac cannot tell.
    func currentFrame() -> UInt64?
    // Ends every transfer and gives the device back to macOS.
    func close()
}

public protocol USBHostInterface: AnyObject, Sendable {
    // SET_INTERFACE through the Mac's stack; the pipes of the setting before end.
    func selectAlternateSetting(_ alternate: UInt8) throws(USBHostFailure)
    // The pipe of an endpoint of the current alternate setting, by its address.
    func pipe(_ address: UInt8) throws(USBHostFailure) -> any USBHostPipe
    func close()
}

public protocol USBHostPipe: AnyObject, Sendable {
    // What the endpoint sent, `length` bytes at most: a short packet ends it.
    func read(_ length: Int, completion: @escaping @Sendable (Result<Data, USBHostFailure>) -> Void)
    // Sends `data`, a zero-length packet when it is empty; the result holds nothing.
    func write(_ data: Data, completion: @escaping @Sendable (Result<Data, USBHostFailure>) -> Void)
    // CLEAR_FEATURE(ENDPOINT_HALT) and the data toggle back to 0, through the Mac's stack.
    func clearStall() throws(USBHostFailure)
    // An isochronous transfer from the Mac controller's frame `frame` on, one packet a service interval: what each
    // interval read, `lengths` bytes at most each (ADR-0208).
    func readIsochronous(_ lengths: [Int], frame: UInt64, completion: @escaping USBIsochronousCompletion)
    // Each packet in its own service interval from the frame on, an empty one as a zero-length packet.
    func writeIsochronous(_ packets: [Data], frame: UInt64, completion: @escaping USBIsochronousCompletion)
}

// Each service interval's result, what it read or nothing for OUT, or how the whole transfer failed.
public typealias USBIsochronousCompletion = @Sendable (Result<[Result<Data, USBHostFailure>], USBHostFailure>) -> Void

// A setup packet (USB 2.0, 9.3).
public struct USBDeviceRequest: Hashable, Sendable {
    public var requestType: UInt8
    public var request: UInt8
    public var value: UInt16
    public var index: UInt16
    public var length: UInt16

    public init(requestType: UInt8, request: UInt8, value: UInt16 = 0, index: UInt16 = 0, length: UInt16 = 0) {
        self.requestType = requestType
        self.request = request
        self.value = value
        self.index = index
        self.length = length
    }

    public var isIn: Bool {
        requestType & 0x80 != 0
    }

    // GET_STATUS of the device, which any device in the address or configured state answers (USB 2.0, 9.4.5).
    public static let deviceStatus = USBDeviceRequest(requestType: 0x80, request: 0x00, length: 2)
}

// The speed the Mac's bus runs a device at.
public enum USBConnectionSpeed: String, Hashable, Sendable, CaseIterable {
    case low, full, high
    case superSpeed = "super"
    case superSpeedPlus = "superPlus"

    // A SuperSpeed device needs a USB 3 port; the others take a USB 2 one.
    public var isSuperSpeed: Bool {
        self == .superSpeed || self == .superSpeedPlus
    }
}

// What a request, a transfer or a call on the Mac's stack ended with, as IOKit's return codes name it.
public enum USBHostFailure: Error, Hashable, Sendable {
    // The endpoint answered with a STALL.
    case stalled
    // The device sent more than the transfer had room for.
    case overrun
    // The Mac's stack has the device or the interface not ready yet.
    case notReady
    // The device left the Mac.
    case gone
    // The device did not answer, or not in time.
    case notResponding
    // The transfer was aborted.
    case aborted
    // Any other IOReturn.
    case failed(Int32)
}

extension USBHostFailure: CustomStringConvertible {
    public var description: String {
        switch self {
        case .stalled: "the endpoint stalled"
        case .overrun: "the device sent more than was asked"
        case .notReady: "the Mac has it not ready yet"
        case .gone: "the device left the Mac"
        case .notResponding: "the device did not answer"
        case .aborted: "the transfer was aborted"
        case .failed(let code): String(format: "IOKit's error 0x%08x", UInt32(bitPattern: code))
        }
    }
}
