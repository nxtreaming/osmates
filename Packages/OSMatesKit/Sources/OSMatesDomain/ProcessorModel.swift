import Foundation

// What the guest of a machine on OSMates' engine is told of its processor, fixed when the machine is made (ADR-0096).
public struct ProcessorModel: Codable, Hashable, Sendable {
    public var manufacturer: String
    public var name: String
    // MHz, SMBIOS's Max Speed and Current Speed.
    public var clockSpeed: UInt16
    public var midr: UInt32

    public init(manufacturer: String, name: String, clockSpeed: UInt16, midr: UInt32) {
        self.manufacturer = manufacturer
        self.name = name
        self.clockSpeed = clockSpeed
        self.midr = midr
    }

    // A change here changes only machines made after it.
    public static let standard = ProcessorModel(
        manufacturer: "OSMates", name: "OSMates Virtual CPU", clockSpeed: 3072, midr: 0x610F_0000)

    public static func standard(for engine: VirtualMachineEngineKind) -> ProcessorModel? {
        switch engine {
        case .hypervisor: standard
        case .virtualization: nil
        }
    }

    public static let maximumTextLength = 64

    public func validate() throws {
        guard Self.isSMBIOSText(name) else { throw ProcessorModelError.invalidName(name) }
        guard Self.isSMBIOSText(manufacturer) else { throw ProcessorModelError.invalidManufacturer(manufacturer) }
        guard clockSpeed != 0 else { throw ProcessorModelError.unknownClockSpeed }
        guard (midr >> 16) & 0xF == 0xF else { throw ProcessorModelError.invalidMIDR(midr) }
    }

    // Printable US-ASCII, which DSP0134 6.1.3 advises for older parsers; a NUL would end the string early.
    private static func isSMBIOSText(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        return (1...maximumTextLength).contains(bytes.count) && bytes.allSatisfy { (0x20...0x7E).contains($0) }
            && bytes.first != 0x20 && bytes.last != 0x20
    }
}

public enum ProcessorModelError: Error, Equatable, Sendable {
    case invalidName(String)
    case invalidManufacturer(String)
    case unknownClockSpeed
    case invalidMIDR(UInt32)
    case notOnThisEngine
}

extension ProcessorModelError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .invalidName(let name):
            "\(String(reflecting: name)) cannot name a processor: \(Self.textRule)"
        case .invalidManufacturer(let maker):
            "\(String(reflecting: maker)) cannot be a processor's maker: \(Self.textRule)"
        case .unknownClockSpeed:
            "A processor's speed is 1 to 65535 MHz: SMBIOS reads 0 as unknown."
        case .invalidMIDR(let midr):
            "0x\(String(format: "%08X", midr)) is not an Armv8 MIDR_EL1: its bits 19 to 16 are 0xF."
        case .notOnThisEngine:
            "Virtualization.framework sets its guests' processor; only machines on OSMates' engine have a processor "
                + "to name."
        }
    }

    private static let textRule =
        "use 1 to \(ProcessorModel.maximumTextLength) printable ASCII characters, without a space at either end."
}
