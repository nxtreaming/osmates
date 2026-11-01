import Foundation

// An active boot option, an EFI_LOAD_OPTION of UEFI 2.10 section 3.1.3, for a device the firmware boots the way it
// boots removable media: from \EFI\BOOT\BOOTAA64.EFI on a file system the device holds.
public struct UEFIBootOption: Hashable, Sendable {
    public var description: String
    public var device: [UEFIDevicePathNode]

    public init(description: String, device: [UEFIDevicePathNode]) {
        self.description = description
        self.device = device
    }

    public var loadOption: Data {
        var path = device.reduce(into: Data()) { $0.append($1.encoded) }
        path.append(contentsOf: [0x7F, 0xFF, 0x04, 0x00])
        var option = Data()
        option.append(little: UInt32(1))
        option.append(little: UInt16(path.count))
        for unit in description.utf16 + [0] {
            option.append(little: unit)
        }
        option.append(path)
        return option
    }
}

extension UEFIBootOption {
    // Windows Boot Manager on the imported disk's EFI system partition, as Windows' own option names it (ADR-0117).
    public static func windowsBootManager(_ boot: WindowsBoot) -> UEFIBootOption {
        UEFIBootOption(
            description: "Windows Boot Manager",
            device: [
                .hardDrive(
                    partition: boot.partition, start: boot.firstLBA, size: boot.sectors, signature: boot.partitionGUID),
                .filePath("\\EFI\\Microsoft\\Boot\\bootmgfw.efi"),
            ])
    }
}

// The device path nodes of UEFI 2.10 section 10.3 that lead to a drive on a USB root hub port, and to a file on a GPT
// partition.
public enum UEFIDevicePathNode: Hashable, Sendable {
    // A PCI root bridge, ACPI _HID PNP0A03, with its _UID.
    case pciRoot(UInt32)
    case pci(device: UInt8, function: UInt8)
    case usb(port: UInt8, interface: UInt8)
    // A GPT partition by its number, first block, length in blocks and unique GUID (section 10.3.5.1).
    case hardDrive(partition: UInt32, start: UInt64, size: UInt64, signature: UUID)
    // A file's path on the partition, in UTF-16 with a null (section 10.3.5.4).
    case filePath(String)

    var encoded: Data {
        var node = Data()
        switch self {
        case .pciRoot(let uid):
            node.append(contentsOf: [0x02, 0x01, 12, 0])
            node.append(little: UInt32(0x0A03_41D0))
            node.append(little: uid)
        case .pci(let device, let function):
            node.append(contentsOf: [0x01, 0x01, 6, 0, function, device])
        case .usb(let port, let interface):
            node.append(contentsOf: [0x03, 0x05, 6, 0, port, interface])
        case .hardDrive(let partition, let start, let size, let signature):
            node.append(contentsOf: [0x04, 0x01, 42, 0])
            node.append(little: partition)
            node.append(little: start)
            node.append(little: size)
            node.append(signature.efi)
            // GPT, and a GUID signature.
            node.append(contentsOf: [0x02, 0x02])
        case .filePath(let path):
            let units = Array(path.utf16) + [0]
            node.append(contentsOf: [0x04, 0x04])
            node.append(little: UInt16(4 + units.count * 2))
            for unit in units {
                node.append(little: unit)
            }
        }
        return node
    }
}

extension FirmwareVariableStore {
    // `option` as Boot#### and BootNext, so that the firmware boots it at its next start only.
    public mutating func bootNext(_ option: UEFIBootOption, number: UInt16) {
        let attributes = Attributes.nonVolatile | Attributes.bootService | Attributes.runtime
        set(
            Variable(
                name: String(format: "Boot%04X", number), vendor: SecureBoot.globalVariable, attributes: attributes,
                data: option.loadOption))
        var next = Data()
        next.append(little: number)
        set(Variable(name: "BootNext", vendor: SecureBoot.globalVariable, attributes: attributes, data: next))
    }
}

extension FirmwareVariableStore {
    // `option` as Boot#### at the front of BootOrder, before the options the firmware made (ADR-0117).
    public mutating func bootFirst(_ option: UEFIBootOption, number: UInt16) {
        let attributes = Attributes.nonVolatile | Attributes.bootService | Attributes.runtime
        set(
            Variable(
                name: String(format: "Boot%04X", number), vendor: SecureBoot.globalVariable, attributes: attributes,
                data: option.loadOption))
        var order = Data()
        order.append(little: number)
        if let current = self["BootOrder", SecureBoot.globalVariable]?.data {
            for index in stride(from: 0, to: current.count - 1, by: 2) {
                let other = current.little(UInt16.self, at: index)
                if other != number { order.append(little: other) }
            }
        }
        set(Variable(name: "BootOrder", vendor: SecureBoot.globalVariable, attributes: attributes, data: order))
    }
}
