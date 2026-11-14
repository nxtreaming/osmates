import Foundation

// A device's descriptors as the Mac read them from it: its device descriptor and its configuration's descriptor set
// (USB 3.2 chapter 9). The bytes come from the device, which anyone may have built, so every length is checked
// before it is read (ADR-0191).
public struct USBDescriptors: Hashable, Sendable {
    public var vendorID: UInt16
    public var productID: UInt16
    // BCD, as 0x0320 for USB 3.2.
    public var usbVersion: UInt16
    public var deviceRelease: UInt16
    public var deviceClass: USBClassCode
    public var deviceSubclass: UInt8
    public var deviceProtocol: UInt8
    // As a power of two at SuperSpeed and above, in bytes below.
    public var controlPacketSize: UInt8
    // Nil while the device is not configured.
    public var configuration: USBConfiguration?

    public static let deviceDescriptorLength = 18
    static let configurationDescriptorLength = 9

    public init(
        vendorID: UInt16, productID: UInt16, usbVersion: UInt16 = 0x0200, deviceRelease: UInt16 = 0x0100,
        deviceClass: USBClassCode = .perInterface, deviceSubclass: UInt8 = 0, deviceProtocol: UInt8 = 0,
        controlPacketSize: UInt8 = 64, configuration: USBConfiguration? = nil
    ) {
        self.vendorID = vendorID
        self.productID = productID
        self.usbVersion = usbVersion
        self.deviceRelease = deviceRelease
        self.deviceClass = deviceClass
        self.deviceSubclass = deviceSubclass
        self.deviceProtocol = deviceProtocol
        self.controlPacketSize = controlPacketSize
        self.configuration = configuration
    }

    // `configuration` nil: the device is not configured.
    public init(device: Data, configuration: Data?) throws(USBDescriptorError) {
        let bytes = [UInt8](device)
        guard bytes.count >= Self.deviceDescriptorLength else { throw .short(.device, bytes.count) }
        guard bytes[0] >= Self.deviceDescriptorLength else { throw .badLength(.device, Int(bytes[0])) }
        guard bytes[1] == USBDescriptorType.device.rawValue else { throw .wrongType(.device, bytes[1]) }
        self.init(
            vendorID: Self.word(bytes, 8), productID: Self.word(bytes, 10), usbVersion: Self.word(bytes, 2),
            deviceRelease: Self.word(bytes, 12), deviceClass: USBClassCode(rawValue: bytes[4]),
            deviceSubclass: bytes[5], deviceProtocol: bytes[6], controlPacketSize: bytes[7],
            configuration: try configuration.map { data throws(USBDescriptorError) in try USBConfiguration(data) })
    }

    static func word(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    // Every interface of every alternate setting, whose classes ADR-0086 decision 17 reads.
    public var interfaces: [USBInterface] {
        configuration?.interfaces ?? []
    }

    // A camera's or a sound device's streams, which only alternate settings may have.
    public var hasIsochronousEndpoints: Bool {
        interfaces.contains { $0.endpoints.contains { $0.transfer == .isochronous } }
    }

    // The classes a guest's drivers would bind, the device's own first, each once.
    public var classes: [USBClassCode] {
        var seen: [USBClassCode] = []
        let all =
            [deviceClass] + (configuration?.functions.map(\.functionClass) ?? []) + interfaces.map(\.interfaceClass)
        for code in all where code != .perInterface && !seen.contains(code) {
            seen.append(code)
        }
        return seen
    }

    // What the descriptors tell of the link: ep0 of 2^9 bytes is SuperSpeed's alone; a bulk endpoint of 512 bytes is
    // high speed's, one of 64 or fewer full speed's (USB 2.0 5.8.3). Nil when nothing tells.
    public var speed: USBLinkSpeed? {
        if usbVersion >= 0x0300, controlPacketSize == 9 { return .superSpeed }
        let bulk = interfaces.flatMap(\.endpoints).filter { $0.transfer == .bulk }.map(\.maximumPacketSize)
        if bulk.contains(where: { $0 >= 512 }) { return .high }
        if !bulk.isEmpty, bulk.allSatisfy({ $0 <= 64 }) { return .full }
        let periodic = interfaces.flatMap(\.endpoints).filter {
            $0.transfer == .interrupt || $0.transfer == .isochronous
        }
        if periodic.contains(where: { $0.maximumPacketSize > 1023 || $0.additionalTransactions > 0 }) { return .high }
        return nil
    }
}

public struct USBConfiguration: Hashable, Sendable {
    public var value: UInt8
    public var interfaces: [USBInterface]
    // Interface association descriptors, which group a function's interfaces, as a camera's or a modem's.
    public var functions: [USBFunction]

    // A set's length is 16 bits, so its bytes bound every count.
    public static let maximumLength = Int(UInt16.max)

    public init(value: UInt8 = 1, interfaces: [USBInterface] = [], functions: [USBFunction] = []) {
        self.value = value
        self.interfaces = interfaces
        self.functions = functions
    }

    // wTotalLength names the set's bytes; one shorter than its own descriptor, or past the bytes read, is refused, as is
    // a descriptor that runs past it. Descriptors of other types, such as HID's or a class's own, are skipped.
    public init(_ data: Data) throws(USBDescriptorError) {
        let bytes = [UInt8](data.prefix(Self.maximumLength))
        let header = USBDescriptors.configurationDescriptorLength
        guard bytes.count >= header else { throw .short(.configuration, bytes.count) }
        guard bytes[0] >= header else { throw .badLength(.configuration, Int(bytes[0])) }
        guard bytes[1] == USBDescriptorType.configuration.rawValue else { throw .wrongType(.configuration, bytes[1]) }
        let total = Int(USBDescriptors.word(bytes, 2))
        guard total >= Int(bytes[0]) else { throw .badLength(.configuration, total) }
        guard total <= bytes.count else { throw .truncated(declared: total, read: bytes.count) }
        var interfaces: [USBInterface] = []
        var functions: [USBFunction] = []
        var offset = Int(bytes[0])
        while offset < total {
            guard total - offset >= 2 else { throw .truncated(declared: total, read: offset) }
            let length = Int(bytes[offset])
            guard length >= 2 else { throw .badLength(.other, length) }
            guard length <= total - offset else { throw .truncated(declared: total, read: offset) }
            let descriptor = bytes[offset..<(offset + length)]
            switch USBDescriptorType(rawValue: bytes[offset + 1]) {
            case .interface:
                interfaces.append(try USBInterface(descriptor))
            case .endpoint:
                // An endpoint before any interface belongs to none, which the guest's drivers ignore too.
                let endpoint = try USBEndpoint(descriptor)
                if !interfaces.isEmpty {
                    interfaces[interfaces.count - 1].endpoints.append(endpoint)
                }
            case .interfaceAssociation:
                functions.append(try USBFunction(descriptor))
            // A companion follows its endpoint; one that is short, or follows none, is left out.
            case .superSpeedEndpointCompanion where length >= 6:
                Self.companion(&interfaces, bytes: Int(USBDescriptors.word(bytes, offset + 4)))
            case .superSpeedPlusIsochronousCompanion where length >= 8:
                let low = Int(USBDescriptors.word(bytes, offset + 4))
                Self.companion(&interfaces, bytes: low | Int(USBDescriptors.word(bytes, offset + 6)) << 16)
            default:
                break
            }
            offset += length
        }
        self.init(value: bytes[5], interfaces: interfaces, functions: functions)
    }

    // The bytes a service interval of the last endpoint read; a SuperSpeedPlus companion's follow the SuperSpeed one's.
    private static func companion(_ interfaces: inout [USBInterface], bytes: Int) {
        guard let last = interfaces.indices.last, !interfaces[last].endpoints.isEmpty else { return }
        interfaces[last].endpoints[interfaces[last].endpoints.count - 1].bytesPerInterval = bytes
    }
}

public struct USBInterface: Hashable, Sendable {
    public var number: UInt8
    public var alternate: UInt8
    public var interfaceClass: USBClassCode
    public var subclass: UInt8
    public var interfaceProtocol: UInt8
    public var endpoints: [USBEndpoint]

    static let length = 9

    public init(
        number: UInt8, alternate: UInt8 = 0, interfaceClass: USBClassCode, subclass: UInt8 = 0,
        interfaceProtocol: UInt8 = 0, endpoints: [USBEndpoint] = []
    ) {
        self.number = number
        self.alternate = alternate
        self.interfaceClass = interfaceClass
        self.subclass = subclass
        self.interfaceProtocol = interfaceProtocol
        self.endpoints = endpoints
    }

    init(_ descriptor: ArraySlice<UInt8>) throws(USBDescriptorError) {
        let bytes = Array(descriptor)
        guard bytes.count >= Self.length else { throw .badLength(.interface, bytes.count) }
        self.init(
            number: bytes[2], alternate: bytes[3], interfaceClass: USBClassCode(rawValue: bytes[5]),
            subclass: bytes[6], interfaceProtocol: bytes[7])
    }
}

public struct USBEndpoint: Hashable, Sendable {
    public var address: UInt8
    public var transfer: USBTransferType
    // Bits 10 to 0 of wMaxPacketSize.
    public var maximumPacketSize: Int
    // Bits 12 and 11: more transactions a microframe at high speed.
    public var additionalTransactions: Int
    // bInterval, which the transfer type and the link's speed read (USB 2.0 9.6.6).
    public var interval: UInt8
    // A SuperSpeed endpoint's bytes a service interval, from its companion descriptors (USB 3.2 9.6.7 and 9.6.8); nil
    // without one.
    public var bytesPerInterval: Int?

    static let length = 7

    public init(
        address: UInt8, transfer: USBTransferType, maximumPacketSize: Int, additionalTransactions: Int = 0,
        interval: UInt8 = 0, bytesPerInterval: Int? = nil
    ) {
        self.address = address
        self.transfer = transfer
        self.maximumPacketSize = maximumPacketSize
        self.additionalTransactions = additionalTransactions
        self.interval = interval
        self.bytesPerInterval = bytesPerInterval
    }

    init(_ descriptor: ArraySlice<UInt8>) throws(USBDescriptorError) {
        let bytes = Array(descriptor)
        guard bytes.count >= Self.length else { throw .badLength(.endpoint, bytes.count) }
        let size = USBDescriptors.word(bytes, 4)
        self.init(
            address: bytes[2], transfer: USBTransferType(attributes: bytes[3]),
            maximumPacketSize: Int(size & 0x07FF), additionalTransactions: Int((size >> 11) & 0x3),
            interval: bytes[6])
    }

    public var isIn: Bool {
        address & 0x80 != 0
    }
}

public struct USBFunction: Hashable, Sendable {
    public var firstInterface: UInt8
    public var interfaceCount: UInt8
    public var functionClass: USBClassCode

    static let length = 8

    public init(firstInterface: UInt8, interfaceCount: UInt8, functionClass: USBClassCode) {
        self.firstInterface = firstInterface
        self.interfaceCount = interfaceCount
        self.functionClass = functionClass
    }

    init(_ descriptor: ArraySlice<UInt8>) throws(USBDescriptorError) {
        let bytes = Array(descriptor)
        guard bytes.count >= Self.length else { throw .badLength(.interfaceAssociation, bytes.count) }
        self.init(
            firstInterface: bytes[2], interfaceCount: bytes[3], functionClass: USBClassCode(rawValue: bytes[4]))
    }
}

public enum USBTransferType: String, Codable, Hashable, Sendable, CaseIterable {
    case control, isochronous, bulk, interrupt

    init(attributes: UInt8) {
        switch attributes & 0x3 {
        case 0: self = .control
        case 1: self = .isochronous
        case 2: self = .bulk
        default: self = .interrupt
        }
    }
}

// bDescriptorType of the descriptors the parser reads.
public enum USBDescriptorType: UInt8, Hashable, Sendable {
    case device = 1
    case configuration = 2
    case interface = 4
    case endpoint = 5
    case interfaceAssociation = 11
    case superSpeedEndpointCompanion = 48
    case superSpeedPlusIsochronousCompanion = 49
}

public enum USBDescriptorError: Error, Hashable, Sendable {
    public enum Part: String, Hashable, Sendable {
        case device, configuration, interface, endpoint, interfaceAssociation, other
    }

    case short(Part, Int)
    case badLength(Part, Int)
    case wrongType(Part, UInt8)
    case truncated(declared: Int, read: Int)
}

extension USBDescriptorError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .short(let part, let count): "its \(part.words) descriptor has only \(count) bytes"
        case .badLength(let part, let length): "a \(part.words) descriptor gives a length of \(length)"
        case .wrongType(let part, let type): "its \(part.words) descriptor has type \(type)"
        case .truncated(let declared, let read):
            "its configuration names \(declared) bytes of descriptors, but they end after \(read)"
        }
    }
}

extension USBDescriptorError.Part {
    var words: String {
        switch self {
        case .device: "device"
        case .configuration: "configuration"
        case .interface: "interface"
        case .endpoint: "endpoint"
        case .interfaceAssociation: "interface association"
        case .other: "class"
        }
    }
}
