import Foundation

// SMBIOS 3.9.0 section 7.2.1 stores the system UUID with its first three fields little-endian, as UEFI and ACPI's
// ToUUID store a GUID; Windows shows it in that order (ADR-0039, ADR-0117).
extension UUID {
    public var mixedEndianBytes: [UInt8] {
        let bytes = withUnsafeBytes(of: uuid, Array.init)
        return [bytes[3], bytes[2], bytes[1], bytes[0], bytes[5], bytes[4], bytes[7], bytes[6]] + bytes[8...]
    }

    public init?(mixedEndianBytes bytes: [UInt8]) {
        guard bytes.count == 16 else { return nil }
        let b = bytes
        self.init(
            uuid: (
                b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
            ))
    }

    // SMBIOS reads all zeros and all ones as no UUID.
    public var isUsableSystemUUID: Bool {
        let bytes = withUnsafeBytes(of: uuid, Array.init)
        return bytes.contains { $0 != 0 } && bytes.contains { $0 != 0xFF }
    }
}
