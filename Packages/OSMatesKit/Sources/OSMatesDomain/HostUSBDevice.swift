import Foundation

// A USB device on the Mac that macOS gave OSMates in its Virtual Machine Accessories menu, as its descriptors and
// its strings describe it (ADR-0191). `registryID` names it on this Mac while it stays plugged in.
public struct HostUSBDevice: Codable, Hashable, Sendable, Identifiable {
    public var registryID: UInt64
    public var vendorID: UInt16
    public var productID: UInt16
    public var name: String?
    public var manufacturer: String?
    public var serial: String?
    public var usbVersion: String
    public var speed: USBLinkSpeed?
    public var deviceClass: USBClassCode
    // The classes of the device, its functions and its interfaces, each once.
    public var classes: [USBClassCode]
    public var interfaces: [USBInterfaceSummary]
    public var isochronous: Bool
    // False while the device is not configured, when its interfaces are unknown.
    public var configured: Bool

    public var id: UInt64 { registryID }

    public init(
        registryID: UInt64, descriptors: USBDescriptors, name: String? = nil, manufacturer: String? = nil,
        serial: String? = nil
    ) {
        self.registryID = registryID
        vendorID = descriptors.vendorID
        productID = descriptors.productID
        self.name = USBStrings.cleaned(name)
        self.manufacturer = USBStrings.cleaned(manufacturer)
        self.serial = USBStrings.cleaned(serial)
        usbVersion = USBStrings.version(descriptors.usbVersion)
        speed = descriptors.speed
        deviceClass = descriptors.deviceClass
        classes = descriptors.classes
        interfaces = descriptors.interfaces.map(USBInterfaceSummary.init)
        isochronous = descriptors.hasIsochronousEndpoints
        configured = descriptors.configuration != nil
    }

    public var key: USBDeviceKey {
        USBDeviceKey(vendorID: vendorID, productID: productID, serial: serial)
    }

    // `046d:c52b`
    public var hexID: String {
        USBDeviceKey.hex(vendorID, productID)
    }

    // The product's own name, else the maker's with the ID, else the ID alone.
    public var displayName: String {
        if let name { return name }
        if let manufacturer { return "\(manufacturer) device \(hexID)" }
        return "USB device \(hexID)"
    }

    // The name, with the serial when another device of the list has the same vendor and product.
    public func label(among devices: [HostUSBDevice]) -> String {
        let twins = devices.contains {
            $0.registryID != registryID && $0.vendorID == vendorID && $0.productID == productID
        }
        guard twins else { return displayName }
        return "\(displayName) (\(serial.map { "serial \($0)" } ?? "no serial"))"
    }

    // ADR-0086 decision 17's classes, from the device, a function or any interface of any alternate setting.
    public var networkClasses: [USBClassCode] {
        classes.filter(\.reachesNetwork)
    }
}

// What a listing shows of an interface: a camera's video streaming interface in its alternate setting 1, say.
public struct USBInterfaceSummary: Codable, Hashable, Sendable {
    public var number: Int
    public var alternate: Int
    public var interfaceClass: USBClassCode
    public var subclass: Int
    public var interfaceProtocol: Int
    public var transfers: [USBTransferType]

    public init(_ interface: USBInterface) {
        number = Int(interface.number)
        alternate = Int(interface.alternate)
        interfaceClass = interface.interfaceClass
        subclass = Int(interface.subclass)
        interfaceProtocol = Int(interface.interfaceProtocol)
        var transfers: [USBTransferType] = []
        for transfer in interface.endpoints.map(\.transfer) where !transfers.contains(transfer) {
            transfers.append(transfer)
        }
        self.transfers = transfers
    }
}

// bDeviceClass, bFunctionClass or bInterfaceClass, as usb.org assigns them.
public struct USBClassCode: RawRepresentable, Codable, Hashable, Sendable, Comparable, CustomStringConvertible {
    public var rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let perInterface = USBClassCode(rawValue: 0x00)
    public static let audio = USBClassCode(rawValue: 0x01)
    public static let communications = USBClassCode(rawValue: 0x02)
    public static let hid = USBClassCode(rawValue: 0x03)
    public static let printer = USBClassCode(rawValue: 0x07)
    public static let massStorage = USBClassCode(rawValue: 0x08)
    public static let hub = USBClassCode(rawValue: 0x09)
    public static let cdcData = USBClassCode(rawValue: 0x0A)
    public static let smartCard = USBClassCode(rawValue: 0x0B)
    public static let video = USBClassCode(rawValue: 0x0E)
    public static let wirelessController = USBClassCode(rawValue: 0xE0)
    public static let miscellaneous = USBClassCode(rawValue: 0xEF)
    public static let applicationSpecific = USBClassCode(rawValue: 0xFE)
    public static let vendorSpecific = USBClassCode(rawValue: 0xFF)

    // A USB network adapter's classes: CDC's control and data, Bluetooth and RNDIS, and the vendor class common USB
    // Ethernet chips use, which would carry the guest's traffic around OSMates' filter (ADR-0086 decision 17).
    public static let network: [USBClassCode] = [.communications, .cdcData, .wirelessController, .vendorSpecific]

    public var reachesNetwork: Bool {
        Self.network.contains(self)
    }

    // usb.org's names of the classes a listing meets most.
    public var name: String {
        switch rawValue {
        case 0x00: "defined by its interfaces"
        case 0x01: "audio"
        case 0x02: "communications"
        case 0x03: "HID"
        case 0x05: "physical"
        case 0x06: "image"
        case 0x07: "printer"
        case 0x08: "mass storage"
        case 0x09: "hub"
        case 0x0A: "CDC data"
        case 0x0B: "smart card"
        case 0x0D: "content security"
        case 0x0E: "video"
        case 0x0F: "personal healthcare"
        case 0x10: "audio/video"
        case 0x11: "billboard"
        case 0x12: "USB Type-C bridge"
        case 0xDC: "diagnostic"
        case 0xE0: "wireless controller"
        case 0xEF: "miscellaneous"
        case 0xFE: "application-specific"
        case 0xFF: "vendor-specific"
        default: String(format: "class 0x%02X", rawValue)
        }
    }

    public var description: String {
        String(format: "%@ (0x%02X)", name, rawValue)
    }

    public static func < (lhs: USBClassCode, rhs: USBClassCode) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(UInt8.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// What the descriptors tell of the link, which full and high speed only bulk endpoints do.
public enum USBLinkSpeed: String, Codable, Hashable, Sendable, CaseIterable {
    case full, high
    case superSpeed = "super"

    public var words: String {
        switch self {
        case .full: "full speed (12 Mb/s)"
        case .high: "high speed (480 Mb/s)"
        case .superSpeed: "SuperSpeed (5 Gb/s or more)"
        }
    }
}

// How a machine remembers a device, which it attaches again when it comes back: its vendor, product and serial. A
// device without a serial is any device of its model (ADR-0191).
public struct USBDeviceKey: Codable, Hashable, Sendable, CustomStringConvertible {
    public var vendorID: UInt16
    public var productID: UInt16
    public var serial: String?
    // Its name when it was attached, which the listing shows while it is away.
    public var name: String?

    public init(vendorID: UInt16, productID: UInt16, serial: String? = nil, name: String? = nil) {
        self.vendorID = vendorID
        self.productID = productID
        self.serial = serial
        self.name = name
    }

    public static func hex(_ vendor: UInt16, _ product: UInt16) -> String {
        String(format: "%04x:%04x", vendor, product)
    }

    public var hexID: String {
        Self.hex(vendorID, productID)
    }

    public func matches(_ device: HostUSBDevice) -> Bool {
        device.vendorID == vendorID && device.productID == productID && device.serial == serial
    }

    // The same device, whatever name it had.
    public func identifies(_ other: USBDeviceKey) -> Bool {
        vendorID == other.vendorID && productID == other.productID && serial == other.serial
    }

    public var displayName: String {
        name ?? "USB device \(hexID)"
    }

    // `046d:c52b`, or `046d:c52b serial 1234`
    public var description: String {
        hexID + (serial.map { " serial \($0)" } ?? "")
    }

    // A machine remembers each device once, at most this many.
    public static let mostRemembered = 32

    public static func remembering(_ key: USBDeviceKey, in keys: [USBDeviceKey]) -> [USBDeviceKey] {
        var kept = keys.filter { !$0.identifies(key) }
        kept.append(key)
        return Array(kept.suffix(mostRemembered))
    }

    public static func forgetting(_ key: USBDeviceKey, in keys: [USBDeviceKey]) -> [USBDeviceKey] {
        keys.filter { !$0.identifies(key) }
    }
}

// The device a request names: `vendor:product` in hex, and its serial when two have that ID.
public struct USBDeviceSelector: Codable, Hashable, Sendable, CustomStringConvertible {
    public var vendorID: UInt16
    public var productID: UInt16
    public var serial: String?

    public init(vendorID: UInt16, productID: UInt16, serial: String? = nil) {
        self.vendorID = vendorID
        self.productID = productID
        self.serial = serial
    }

    // `046d:c52b`, hex digits of either case.
    public init(_ text: String, serial: String? = nil) throws(USBSelectorError) {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.count == 4 && $0.allSatisfy(\.isHexDigit) }),
            let vendor = UInt16(parts[0], radix: 16), let product = UInt16(parts[1], radix: 16)
        else { throw .notAnID(text) }
        let serial = serial?.trimmingCharacters(in: .whitespaces)
        if let serial, serial.isEmpty { throw .emptySerial }
        self.init(vendorID: vendor, productID: product, serial: serial)
    }

    public var hexID: String {
        USBDeviceKey.hex(vendorID, productID)
    }

    public var description: String {
        hexID + (serial.map { " serial \($0)" } ?? "")
    }

    public func matches(_ device: HostUSBDevice) -> Bool {
        device.vendorID == vendorID && device.productID == productID && (serial == nil || device.serial == serial)
    }

    public func matches(_ key: USBDeviceKey) -> Bool {
        key.vendorID == vendorID && key.productID == productID && (serial == nil || key.serial == serial)
    }

    // The one device among `devices`, or why there is none: same-model devices need their serial.
    public func pick(from devices: [HostUSBDevice]) throws(USBSelectorError) -> HostUSBDevice {
        let found = devices.filter(matches)
        guard let first = found.first else { throw .noDevice(self) }
        guard found.count == 1 else { throw .ambiguous(self, serials: found.map { $0.serial ?? "" }) }
        return first
    }
}

public enum USBSelectorError: Error, Hashable, Sendable {
    case notAnID(String)
    case emptySerial
    case noDevice(USBDeviceSelector)
    case ambiguous(USBDeviceSelector, serials: [String])
}

extension USBSelectorError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .notAnID(let text): "\(text) is not a USB device's ID: give its vendor and product in hex, as 046d:c52b."
        case .emptySerial: "A serial names a device: give it, or leave it out."
        case .noDevice(let selector): "No USB device \(selector) is given to OSMates."
        case .ambiguous(let selector, let serials):
            "\(serials.count) devices are \(selector.hexID): name one by its serial ("
                + serials.map { $0.isEmpty ? "none" : $0 }.joined(separator: ", ") + ")."
        }
    }
}

// Why a machine does not take a device, whoever asks (ADR-0191).
public enum USBRefusal: Error, Codable, Hashable, Sendable {
    // A network adapter's class on a machine whose policy limits its network, or on a sandbox (ADR-0086 decision 17).
    case networkClass(USBClassCode, sandbox: Bool)
    // An unconfigured device's interfaces cannot be read, so a limited machine cannot tell it is no network adapter.
    case interfacesUnknown(sandbox: Bool)
    // The engine of OSMates' own passes through no device with isochronous endpoints (ADR-0192).
    case isochronous
    // The run has no USB controller to take it: a Linux machine without a display that started without a disc or a
    // remembered device, as ADR-0152 point 4 has it.
    case noController
    // The engine has no passthrough yet.
    case notOnThisEngine

    // ADR-0086 decision 17, for the machine's policy now, over the configuration macOS reports.
    public static func policy(
        for device: HostUSBDevice, egress: EgressMode, sandbox: Bool
    ) -> USBRefusal? {
        guard let limit = USBNetworkLimit(egress: egress, sandbox: sandbox) else { return nil }
        guard device.configured else { return .interfacesUnknown(sandbox: sandbox) }
        return limit.refusal(of: device.classes)
    }

    // The reason, without the device's name.
    public var reason: String {
        switch self {
        case .networkClass(let code, let sandbox):
            "it has a \(code.name) interface (class 0x\(String(format: "%02X", code.rawValue))), as a USB network "
                + "adapter does, and \(sandbox ? "an agent sandbox" : "a machine whose network access is limited") "
                + "takes no device that could reach the network around its filter"
        case .interfacesUnknown(let sandbox):
            "it is not configured, so its interfaces cannot be read, and "
                + "\(sandbox ? "an agent sandbox" : "a machine whose network access is limited") takes only a device "
                + "it can tell is no network adapter"
        case .isochronous:
            "it has isochronous endpoints, as cameras and sound devices do, which this machine's engine does not "
                + "pass through"
        case .noController:
            "this run of the machine has no USB controller: a Linux machine without a display gets one only when it "
                + "starts with a disc or a remembered device"
        case .notOnThisEngine: "this machine's engine passes no USB device through yet"
        }
    }

    // Whether the device could go in once the machine starts again.
    public var waitsForRestart: Bool {
        self == .noController
    }
}

// A machine whose policy limits its network takes no device a network adapter's class could be in: allowlist and
// blocked limit it, a sandbox always does (ADR-0086 decision 17). Nil for a machine whose network is open.
public struct USBNetworkLimit: Hashable, Sendable {
    public var sandbox: Bool

    public init?(egress: EgressMode, sandbox: Bool) {
        guard sandbox || egress != .open else { return nil }
        self.sandbox = sandbox
    }

    // The classes of the device, its functions and its interfaces, of one configuration or of all.
    public func refusal(of classes: [USBClassCode]) -> USBRefusal? {
        classes.first(where: \.reachesNetwork).map { .networkClass($0, sandbox: sandbox) }
    }
}

extension USBRefusal: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case networkClass, interfacesUnknown, isochronous, noController, notOnThisEngine
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .networkClass: .networkClass
        case .interfacesUnknown: .interfacesUnknown
        case .isochronous: .isochronous
        case .noController: .noController
        case .notOnThisEngine: .notOnThisEngine
        }
    }

    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .networkClass:
            self = .networkClass(try coded.value("deviceClass"), sandbox: try coded.value("sandbox"))
        case .interfacesUnknown: self = .interfacesUnknown(sandbox: try coded.value("sandbox"))
        case .isochronous: self = .isochronous
        case .noController: self = .noController
        case .notOnThisEngine: self = .notOnThisEngine
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .networkClass(let code, let sandbox):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(code, "deviceClass")
            try values.encode(sandbox, "sandbox")
        case .interfacesUnknown(let sandbox):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(sandbox, "sandbox")
        case .isochronous, .noController, .notOnThisEngine:
            try CaseEncoder.name(encodedCase, to: encoder)
        }
    }
}

// What a listing warns of before an attach that goes ahead.
public enum USBWarning: String, Codable, Hashable, Sendable, CaseIterable {
    // A camera's or a sound device's streams, which a guest may not get (ADR-0191).
    case isochronous

    public var sentence: String {
        switch self {
        case .isochronous:
            "It has isochronous endpoints, as cameras and sound devices do: the machine may refuse it, or the guest "
                + "may not get its video or sound."
        }
    }

    public static func warnings(for device: HostUSBDevice) -> [USBWarning] {
        device.isochronous ? [.isochronous] : []
    }
}

// Device strings come from the device's firmware: no control or format character reaches a listing, and a string
// descriptor holds at most 126 UTF-16 code units.
public enum USBStrings {
    public static let longest = 126

    public static func cleaned(_ text: String?) -> String? {
        guard let text else { return nil }
        let kept = String(
            String.UnicodeScalarView(
                text.unicodeScalars.filter { scalar in
                    switch scalar.properties.generalCategory {
                    case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate,
                        .unassigned:
                        false
                    default: true
                    }
                }))
        let trimmed = kept.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        var bounded = ""
        for character in trimmed {
            guard bounded.utf16.count + character.utf16.count <= longest else { break }
            bounded.append(character)
        }
        return bounded
    }

    // BCD 0x0320 as `3.2`, 0x0201 as `2.01`.
    public static func version(_ bcd: UInt16) -> String {
        let major = Int(bcd >> 12) * 10 + Int((bcd >> 8) & 0xF)
        let minor = Int((bcd >> 4) & 0xF)
        let sub = Int(bcd & 0xF)
        return sub == 0 ? "\(major).\(minor)" : "\(major).\(minor)\(sub)"
    }
}
