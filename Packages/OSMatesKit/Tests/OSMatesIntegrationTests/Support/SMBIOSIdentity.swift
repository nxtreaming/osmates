import CryptoKit
import Foundation
import OSMatesDomain

// What a machine on the Hypervisor.framework engine tells its guest about itself, by the recipe of ADR-0039.
extension VirtualMachineID {
    var smbiosSerialNumber: String {
        deviceSerial(of: "system")
    }

    // The first 12 hex digits of the version 5 UUID of "<IDENTIFIER>/<name>", which version and variant bits leave
    // as the hash has them; "battery/0" gives the battery's (ADR-0050).
    func deviceSerial(of name: String) -> String {
        let namespace: uuid_t = (
            0x0B, 0xCB, 0x16, 0xB9, 0x48, 0x6F, 0x45, 0xF0, 0x86, 0x53, 0xC9, 0x65, 0x23, 0x21, 0xA0, 0xCC
        )
        var hash = Insecure.SHA1()
        hash.update(data: withUnsafeBytes(of: namespace, Array.init))
        hash.update(data: Data("\(rawValue.uuidString)/\(name)".utf8))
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

// Type 4 of a raw SMBIOS table, as Linux gives it in /sys/firmware/dmi/tables/DMI (DSP0134 7.5).
struct SMBIOSProcessor: Equatable {
    var manufacturer: String
    var version: String
    var processorID: UInt64
    var maxSpeed: UInt16
    var currentSpeed: UInt16

    init(manufacturer: String, version: String, processorID: UInt64, maxSpeed: UInt16, currentSpeed: UInt16) {
        self.manufacturer = manufacturer
        self.version = version
        self.processorID = processorID
        self.maxSpeed = maxSpeed
        self.currentSpeed = currentSpeed
    }

    // Nil without a type 4 before the end of the table.
    init?(tables: [UInt8]) {
        var offset = 0
        while offset + 4 <= tables.count {
            let type = tables[offset]
            let length = Int(tables[offset + 1])
            guard length >= 4, offset + length + 2 <= tables.count else { return nil }
            var strings: [String] = []
            var cursor = offset + length
            if tables[cursor] == 0 {
                cursor += 2
            } else {
                while cursor < tables.count, tables[cursor] != 0 {
                    guard let end = tables[cursor...].firstIndex(of: 0) else { return nil }
                    strings.append(String(decoding: tables[cursor..<end], as: UTF8.self))
                    cursor = end + 1
                }
                cursor += 1
            }
            if type == 4, length >= 0x18 {
                let structure = Array(tables[offset..<offset + length])
                func integer(at field: Int, size: Int) -> UInt64 {
                    (0..<size).reduce(0) { $0 | UInt64(structure[field + $1]) << (8 * $1) }
                }
                func string(at field: Int) -> String {
                    let number = Int(structure[field])
                    return number == 0 || number > strings.count ? "" : strings[number - 1]
                }
                self.init(
                    manufacturer: string(at: 0x07), version: string(at: 0x10),
                    processorID: integer(at: 0x08, size: 8), maxSpeed: UInt16(integer(at: 0x14, size: 2)),
                    currentSpeed: UInt16(integer(at: 0x16, size: 2)))
                return
            }
            guard type != 127 else { return nil }
            offset = cursor
        }
        return nil
    }
}
