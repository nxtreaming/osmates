import Foundation

// A machine's USB devices: those macOS gives OSMates while the machine runs, and those the machine remembers, which
// `vm usb list`, vm_usb_devices and the USB pane show (ADR-0191).
public struct USBDeviceListing: Codable, Hashable, Sendable {
    public var machine: String
    public var availability: USBAvailability
    public var devices: [USBDeviceEntry]
    public var remembered: [USBRememberedDevice]

    public init(
        machine: String, availability: USBAvailability, devices: [USBDeviceEntry] = [],
        remembered: [USBRememberedDevice] = []
    ) {
        self.machine = machine
        self.availability = availability
        self.devices = devices
        self.remembered = remembered
    }

    // The listing of a machine that does not run, which knows only what it remembers.
    public static func remembered(_ keys: [USBDeviceKey], machine: String, availability: USBAvailability)
        -> USBDeviceListing
    {
        USBDeviceListing(
            machine: machine, availability: availability,
            remembered: keys.map { USBRememberedDevice(key: $0, present: false) })
    }

    // Nothing is given to OSMates while the machine could take a device: the person chooses one in macOS's menu.
    public var pointsToAccessoriesMenu: Bool {
        availability == .ready && devices.isEmpty
    }

    // Where the person gives a device to OSMates: no app can ask for one (ADR-0191).
    public static let accessoriesMenu =
        "Give OSMates a device in the Virtual Machine Accessories menu, in the menu bar while a machine runs: "
        + "choose the device there for OSMates, once."
}

// A device as one machine sees it: whether it is attached here, remembered, and why the machine would not take it.
public struct USBDeviceEntry: Codable, Hashable, Sendable, Identifiable {
    public var device: HostUSBDevice
    // The name, with the serial when the listing has another of the same vendor and product.
    public var label: String
    public var attached: Bool
    public var remembered: Bool
    public var refusal: USBRefusal?
    public var warnings: [USBWarning]

    public var id: UInt64 { device.registryID }

    public init(
        device: HostUSBDevice, label: String? = nil, attached: Bool = false, remembered: Bool = false,
        refusal: USBRefusal? = nil, warnings: [USBWarning]? = nil
    ) {
        self.device = device
        self.label = label ?? device.displayName
        self.attached = attached
        self.remembered = remembered
        self.refusal = refusal
        self.warnings = warnings ?? USBWarning.warnings(for: device)
    }
}

public struct USBRememberedDevice: Codable, Hashable, Sendable {
    public var key: USBDeviceKey
    // Plugged in and given to OSMates now.
    public var present: Bool

    public init(key: USBDeviceKey, present: Bool) {
        self.key = key
        self.present = present
    }
}

// Whether the machine takes devices now, and why not.
public enum USBAvailability: Codable, Hashable, Sendable {
    case ready
    // Only a running machine has its devices: macOS gives them to the machine's process (ADR-0191).
    case notRunning
    case notNow(USBNotNow)
    // The run cannot take any device, as USBRefusal says.
    case refused(USBRefusal)
    // macOS did not let OSMates follow its devices, for this reason.
    case unavailable(String)
    // This Mac's macOS is older than this version, which USB passthrough needs (ADR-0221).
    case needsMacOS(MacOSVersion)

    public var sentence: String {
        switch self {
        case .ready: "It takes the devices given to OSMates."
        case .notRunning: "It takes devices while it runs: macOS gives them to a running machine."
        case .notNow(let reason): reason.sentence
        case .refused(let refusal): "It takes no USB device in this run: \(refusal.reason)."
        case .unavailable(let reason): "macOS gives OSMates no USB device: \(reason)."
        case .needsMacOS(let minimum):
            "This Mac doesn't offer \(MacOSFeature.usbPassthrough.spoken ?? ""), which needs macOS "
                + "\(minimum.shortDescription) or later."
        }
    }

    // Before anything else: a Mac without the feature takes no device in any machine.
    public static func on(_ host: HostMacOS) -> USBAvailability? {
        host.has(.usbPassthrough) ? nil : .needsMacOS(MacOSFeature.usbPassthrough.minimum)
    }
}

extension USBAvailability: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case ready, notRunning, notNow, refused, unavailable, needsMacOS
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .ready: .ready
        case .notRunning: .notRunning
        case .notNow: .notNow
        case .refused: .refused
        case .unavailable: .unavailable
        case .needsMacOS: .needsMacOS
        }
    }

    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .ready: self = .ready
        case .notRunning: self = .notRunning
        case .notNow: self = .notNow(try coded.value("reason"))
        case .refused: self = .refused(try coded.value("refusal"))
        case .unavailable: self = .unavailable(try coded.value("reason"))
        case .needsMacOS: self = .needsMacOS(try coded.value("minimum"))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .ready, .notRunning:
            try CaseEncoder.name(encodedCase, to: encoder)
        case .notNow(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        case .refused(let refusal):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(refusal, "refusal")
        case .unavailable(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        case .needsMacOS(let minimum):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(minimum, "minimum")
        }
    }
}

// A device goes in or out only while the run goes on as it is.
public enum USBNotNow: String, Codable, Hashable, Sendable, CaseIterable {
    case starting, paused, stopping, suspended, creating

    public var sentence: String {
        switch self {
        case .starting: "It is starting: wait until it runs."
        case .paused: "It is paused: resume it first."
        case .stopping: "It is stopping."
        case .suspended: "It is suspended: start it to resume it, then attach the device."
        case .creating: "It is being created."
        }
    }
}

// Why a device left a machine.
public enum USBDetachReason: String, Codable, Hashable, Sendable, CaseIterable {
    // The person or an agent detached it.
    case asked
    // It was unplugged, or macOS took it back for another app.
    case unplugged
    // The machine's network access became limited, and the device has a network adapter's class (ADR-0086).
    case policy
}

// What an attach or a detach did, and the device as the machine sees it after.
public struct USBDeviceChange: Codable, Hashable, Sendable {
    public var entry: USBDeviceEntry?
    // The remembered device a detach of a shut-down machine forgot.
    public var key: USBDeviceKey
    // Recorded for the machine's next start, or for when the device comes back.
    public var remembered: Bool

    public init(entry: USBDeviceEntry?, key: USBDeviceKey, remembered: Bool) {
        self.entry = entry
        self.key = key
        self.remembered = remembered
    }

    public var name: String {
        entry?.label ?? key.displayName
    }
}
