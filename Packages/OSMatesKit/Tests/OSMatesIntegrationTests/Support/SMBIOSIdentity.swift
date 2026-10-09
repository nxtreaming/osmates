import CryptoKit
import Foundation
import OSMatesDomain

// What a machine on the Hypervisor.framework engine tells its guest about itself, by the recipe of ADR-0039.
extension VirtualMachineID {
    // The first 12 hex digits of the version 5 UUID of "<IDENTIFIER>/system", which version and variant bits leave
    // as the hash has them.
    var smbiosSerialNumber: String {
        let namespace: uuid_t = (
            0x0B, 0xCB, 0x16, 0xB9, 0x48, 0x6F, 0x45, 0xF0, 0x86, 0x53, 0xC9, 0x65, 0x23, 0x21, 0xA0, 0xCC
        )
        var hash = Insecure.SHA1()
        hash.update(data: withUnsafeBytes(of: namespace, Array.init))
        hash.update(data: Data("\(rawValue.uuidString)/system".utf8))
        return hash.finalize().prefix(6).map { String(format: "%02X", $0) }.joined()
    }

    // The UUID as SMBIOS stores it, its first three fields little-endian, in the UEFI shell's hex dump.
    var smbiosWireDump: String {
        let bytes = withUnsafeBytes(of: rawValue.uuid, Array.init)
        let wire = [bytes[3], bytes[2], bytes[1], bytes[0], bytes[5], bytes[4], bytes[7], bytes[6]] + bytes[8...]
        let hex = wire.map { String(format: "%02X", $0) }
        return hex[0..<8].joined(separator: " ") + "-" + hex[8..<16].joined(separator: " ")
    }
}
