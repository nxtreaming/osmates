import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// What the worker reads of a device the person gave OSMates: its device descriptor, its configuration's descriptor
// set and its strings, which the device's firmware wrote (ADR-0191). The first 18 bytes are the device descriptor, the
// rest the configuration's set; the first 64 bytes also name the device.
enum USBDescriptorsFuzz {
    static let target = FuzzTarget(
        name: "usb-descriptors",
        maximumSize: USBDescriptors.deviceDescriptorLength + USBConfiguration.maximumLength + 1,
        words: [0, 1, 2, 7, 8, 9, 18, 0x3FF, 0x7FF, 0x1800, 0xFFFF],
        tokens: [
            [0x12, 0x01], [0x09, 0x02], [0x09, 0x04], [0x07, 0x05], [0x08, 0x0B], [0x09, 0x21], [0x06, 0x30],
            [0x0A], [0x02], [0xE0], [0xFF], [0x0E], [0x01, 0x00, 0x02],
        ],
        seeds: seeds
    ) { bytes in
        let data = Data(bytes)
        let device = data.prefix(USBDescriptors.deviceDescriptorLength)
        let set = data.dropFirst(USBDescriptors.deviceDescriptorLength)
        let parsed = try? USBDescriptors(device: Data(device), configuration: set.isEmpty ? nil : Data(set))
        // A device the configuration of which does not parse is still listed, as one not configured.
        guard let parsed = parsed ?? (try? USBDescriptors(device: Data(device), configuration: nil)) else { return }
        let interfaces = parsed.interfaces
        if parsed.configuration != nil, interfaces.count > set.count / 9 {
            fatalError("usb-descriptors: more interfaces than the set has room for")
        }
        let endpoints = interfaces.reduce(0) { $0 + $1.endpoints.count }
        if endpoints > set.count / 7 {
            fatalError("usb-descriptors: more endpoints than the set has room for")
        }
        let name = String(decoding: data.prefix(64), as: UTF8.self)
        let record = HostUSBDevice(registryID: 1, descriptors: parsed, name: name, manufacturer: name, serial: name)
        for text in [record.name, record.manufacturer, record.serial].compactMap(\.self) {
            guard text.utf16.count <= USBStrings.longest,
                !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
            else { fatalError("usb-descriptors: a device string kept a control character or its length") }
        }
        if record.isochronous != interfaces.contains(where: { $0.endpoints.contains { $0.transfer == .isochronous } }) {
            fatalError("usb-descriptors: the record's isochronous flag differs from its endpoints")
        }
        let refusal = USBRefusal.policy(for: record, egress: .blocked, sandbox: false)
        if record.configured, record.classes.contains(where: \.reachesNetwork), refusal == nil {
            fatalError("usb-descriptors: a network adapter's class went to a limited machine")
        }
        _ = record.label(among: [record, record])
        _ = parsed.speed
    }

    static var seeds: [FuzzSeed] {
        [
            FuzzSeed("flash-drive", USBDescriptorBytes.flashDrive),
            FuzzSeed("security-key", USBDescriptorBytes.securityKey),
            FuzzSeed("webcam", USBDescriptorBytes.webcam),
            FuzzSeed("ethernet", USBDescriptorBytes.ethernet),
            FuzzSeed(
                "unconfigured", Array(USBDescriptorBytes.flashDrive.prefix(USBDescriptors.deviceDescriptorLength))),
        ]
    }
}

// Descriptors as devices send them, little-endian, for the parser's tests and the fuzz target's seeds.
enum USBDescriptorBytes {
    static func device(
        vendor: UInt16, product: UInt16, usb: UInt16 = 0x0200, deviceClass: UInt8 = 0, subclass: UInt8 = 0,
        protocol: UInt8 = 0, controlPacket: UInt8 = 64
    ) -> [UInt8] {
        [0x12, 0x01] + word(usb) + [deviceClass, subclass, `protocol`, controlPacket] + word(vendor) + word(product)
            + word(0x0100) + [1, 2, 3, 1]
    }

    // The configuration descriptor with its total length, then the descriptors given.
    static func configuration(_ descriptors: [[UInt8]], interfaces: UInt8) -> [UInt8] {
        let body = descriptors.flatMap(\.self)
        return [0x09, 0x02] + word(UInt16(9 + body.count)) + [interfaces, 1, 0, 0x80, 50] + body
    }

    static func interface(
        _ number: UInt8, alternate: UInt8 = 0, endpoints: UInt8, class code: UInt8, subclass: UInt8 = 0,
        protocol: UInt8 = 0
    ) -> [UInt8] {
        [0x09, 0x04, number, alternate, endpoints, code, subclass, `protocol`, 0]
    }

    static func endpoint(_ address: UInt8, _ attributes: UInt8, size: UInt16, interval: UInt8 = 0) -> [UInt8] {
        [0x07, 0x05, address] + [attributes] + word(size) + [interval]
    }

    static func association(first: UInt8, count: UInt8, class code: UInt8) -> [UInt8] {
        [0x08, 0x0B, first, count, code, 0x03, 0x00, 0x00]
    }

    static func word(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8(value >> 8)]
    }

    // A SuperSpeed flash drive: bulk-only mass storage, with its SuperSpeed endpoint companions.
    static let flashDrive =
        device(vendor: 0x0781, product: 0x5581, usb: 0x0320, controlPacket: 9)
        + configuration(
            [
                interface(0, endpoints: 2, class: 0x08, subclass: 0x06, protocol: 0x50),
                endpoint(0x81, 0x02, size: 1024), [0x06, 0x30, 0x0F, 0x00, 0x00, 0x00],
                endpoint(0x02, 0x02, size: 1024), [0x06, 0x30, 0x0F, 0x00, 0x00, 0x00],
            ], interfaces: 1)

    // OTP's keyboard, FIDO's HID and CCID, with their HID and class descriptors.
    static let securityKey =
        device(vendor: 0x1050, product: 0x0407)
        + configuration(
            [
                interface(0, endpoints: 1, class: 0x03, subclass: 1, protocol: 1),
                [0x09, 0x21, 0x11, 0x01, 0x00, 0x01, 0x22, 0x47, 0x00], endpoint(0x81, 0x03, size: 8, interval: 10),
                interface(1, endpoints: 2, class: 0x03),
                [0x09, 0x21, 0x11, 0x01, 0x00, 0x01, 0x22, 0x22, 0x00], endpoint(0x04, 0x03, size: 64, interval: 1),
                endpoint(0x84, 0x03, size: 64, interval: 1),
                interface(2, endpoints: 2, class: 0x0B),
                [0x36, 0x21] + [UInt8](repeating: 0, count: 52), endpoint(0x02, 0x02, size: 64),
                endpoint(0x82, 0x02, size: 64),
            ], interfaces: 3)

    // A UVC camera: its streaming interface has isochronous endpoints only in alternate setting 1.
    static let webcam =
        device(vendor: 0x046D, product: 0x082D, deviceClass: 0xEF, subclass: 2, protocol: 1)
        + configuration(
            [
                association(first: 0, count: 2, class: 0x0E),
                interface(0, endpoints: 1, class: 0x0E, subclass: 1),
                [0x0D, 0x24, 0x01, 0x00, 0x01]
                    + [UInt8](repeating: 0, count: 8),
                endpoint(0x83, 0x03, size: 64, interval: 8),
                interface(1, endpoints: 0, class: 0x0E, subclass: 2),
                interface(1, alternate: 1, endpoints: 1, class: 0x0E, subclass: 2),
                endpoint(0x81, 0x05, size: 0x0BC0, interval: 1),
            ], interfaces: 2)

    // A USB Ethernet adapter on the vendor class, as common chips are.
    static let ethernet =
        device(vendor: 0x0BDA, product: 0x8153, usb: 0x0300, controlPacket: 9)
        + configuration(
            [
                interface(0, endpoints: 3, class: 0xFF, subclass: 0xFF),
                endpoint(0x81, 0x02, size: 1024), endpoint(0x02, 0x02, size: 1024),
                endpoint(0x83, 0x03, size: 2, interval: 8),
            ], interfaces: 1)
}
