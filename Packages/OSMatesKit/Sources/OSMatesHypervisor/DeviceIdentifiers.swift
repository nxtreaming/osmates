import Foundation
import OSMatesDomain

public struct USBDeviceID: Hashable, Sendable, CustomStringConvertible {
    public var vendor: UInt16
    public var product: UInt16

    public init(vendor: UInt16, product: UInt16) {
        self.vendor = vendor
        self.product = product
    }

    // Four hex digits each, as `1209:0005`.
    public init?(_ text: String) {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.isASCIIHex(count: 4, allowingUppercase: true) }),
            let vendor = UInt16(parts[0], radix: 16), let product = UInt16(parts[1], radix: 16)
        else { return nil }
        self.init(vendor: vendor, product: product)
    }

    public var description: String { String(format: "%04x:%04x", vendor, product) }
}

// The IDs that name the maker or the model of a device the guest sees, with who gave each (ADR-0057, whose table
// lists every ID). Free text, such as model names, and IDs that a specification gives an interface stay with their
// devices: virtio's, ACPI's _HIDs, device tree compatibles and fw_cfg's signature.
enum DeviceIdentifiers {
    struct PCI: Hashable {
        var vendor: UInt16
        var device: UInt16
    }

    // pid.codes' vendor with test product IDs, unregistered.
    static let usbVendor: UInt16 = 0x1209
    static let keyboard = USBDeviceID(vendor: usbVendor, product: 0x0001)
    static let tablet = USBDeviceID(vendor: usbVendor, product: 0x0002)
    static let opticalDrive = USBDeviceID(vendor: usbVendor, product: 0x0003)
    static let serialPort = USBDeviceID(vendor: usbVendor, product: 0x0005)
    // The relative mouse of Capture Pointer (ADR-0113).
    static let mouse = USBDeviceID(vendor: usbVendor, product: 0x0006)
    // The sound device (ADR-0099), on the ID ADR-0042 left unused.
    static let audio = USBDeviceID(vendor: usbVendor, product: 0x0004)
    static let audioProduct = "OSMates Audio"
    // The camera (ADR-0198).
    static let camera = USBDeviceID(vendor: usbVendor, product: 0x0007)
    // The security key (ADR-0199).
    static let securityKey = USBDeviceID(vendor: usbVendor, product: 0x0008)
    // The guest agent finds its port by this string, part of the bootstrap (ADR-0040); the IDs may change.
    static let serialPortProduct = "OSMates Serial Port"

    // QEMU's IDs for the same models, from the range Red Hat gave QEMU; unregistered for OSMates.
    static let hostBridge = PCI(vendor: 0x1B36, device: 0x0008)
    static let rootPort = PCI(vendor: 0x1B36, device: 0x000C)
    static let xhci = PCI(vendor: 0x1B36, device: 0x000D)
    static let nvme = PCI(vendor: 0x1B36, device: 0x0010)
    // Red Hat assigned it to OSMates on 2026-10-15, for every PCI function.
    static let pciSubsystem = PCI(vendor: 0x1AF4, device: 0x1101)
    // Windows' hardware IDs carry it, so each GPU binds its own driver (ADR-0057, amendment of 2026-11-14).
    static let acceleratedGPURevision: UInt8 = 2
    // NVMe's IEEE OUI: OSMates has none, a recorded deviation.
    static let nvmeIEEE: [UInt8] = [0, 0, 0]

    // Not registered with T10.
    static let t10Vendor = "OSMates"
    // ACPI leaves the OEM IDs to the OEM; the creator ID is unregistered with the UEFI Forum.
    static let acpiOEM = "OSMATE"
    static let acpiOEMTable = "OSMATES "
    static let acpiCreator = "OSMA"
    // The VM generation counter's `_HID`, of a vendor prefix unregistered with the UEFI Forum (ADR-0064).
    static let generationCounter = "OSMT0001"
    // IBM's vendor ID in the FIFO's TPM_DID_VID and the CRB's TPM_CRB_INTF_ID, as libtpms reports IBM as the TPM's
    // maker (ADR-0022).
    static let tpmDeviceAndVendor: UInt32 = 0x0001 << 16 | 0x1014
}
