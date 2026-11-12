import Foundation

// The ACPI Machine Language that the DSDT holds (ACPI 6.5, chapter 20), as byte strings to concatenate.
enum AML {
    // PkgLength counts its own bytes as well as the content's (20.2.4).
    static func packageLength(_ content: Int) -> [UInt8] {
        if content + 1 < 0x40 { return [UInt8(content + 1)] }
        for count in 2...4 {
            let total = content + count
            guard total < 1 << (4 + 8 * (count - 1)) else { continue }
            var bytes = [UInt8((count - 1) << 6 | total & 0xF)]
            for index in 1..<count {
                bytes.append(UInt8(truncatingIfNeeded: total >> (4 + 8 * (index - 1))))
            }
            return bytes
        }
        preconditionFailure("AML packages hold less than 256 MiB")
    }

    // A NameString: an optional root or parent prefix, then dot-separated segments of up to 4 characters.
    static func name(_ path: String) -> [UInt8] {
        var bytes: [UInt8] = []
        var rest = Substring(path)
        while let first = rest.first, first == "\\" || first == "^" {
            bytes.append(UInt8(ascii: first.unicodeScalars.first ?? "\\"))
            rest = rest.dropFirst()
        }
        let segments = rest.split(separator: ".").map { segment -> [UInt8] in
            precondition(segment.count <= 4, "AML name segments have at most 4 characters")
            return Array(segment.utf8) + [UInt8](repeating: UInt8(ascii: "_"), count: 4 - segment.count)
        }
        switch segments.count {
        case 0: bytes.append(0x00)
        case 1: bytes += segments[0]
        case 2: bytes += [0x2E] + segments[0] + segments[1]
        default: bytes += [0x2F, UInt8(segments.count)] + segments.flatMap { $0 }
        }
        return bytes
    }

    static func integer(_ value: UInt64) -> [UInt8] {
        switch value {
        case 0: [0x00]
        case 1: [0x01]
        case ...0xFF: [0x0A, UInt8(value)]
        case ...0xFFFF: [0x0B] + bytes(UInt16(value))
        case ...0xFFFF_FFFF: [0x0C] + bytes(UInt32(value))
        default: [0x0E] + bytes(value)
        }
    }

    // Always a DWordConst, whatever the value, for a loader to patch in place.
    static func dword(_ value: UInt32) -> [UInt8] {
        [0x0C] + bytes(value)
    }

    static func string(_ text: String) -> [UInt8] {
        [0x0D] + Array(text.utf8) + [0x00]
    }

    static func buffer(_ contents: [UInt8]) -> [UInt8] {
        let body = integer(UInt64(contents.count)) + contents
        return [0x11] + packageLength(body.count) + body
    }

    static func package(_ elements: [[UInt8]]) -> [UInt8] {
        precondition(elements.count < 256, "a Package holds at most 255 elements")
        let body = [UInt8(elements.count)] + elements.flatMap { $0 }
        return [0x12] + packageLength(body.count) + body
    }

    static func scope(_ path: String, _ terms: [UInt8]...) -> [UInt8] {
        let body = name(path) + terms.flatMap { $0 }
        return [0x10] + packageLength(body.count) + body
    }

    static func device(_ path: String, _ terms: [UInt8]...) -> [UInt8] {
        let body = name(path) + terms.flatMap { $0 }
        return [0x5B, 0x82] + packageLength(body.count) + body
    }

    static func declare(_ path: String, _ value: [UInt8]) -> [UInt8] {
        [0x08] + name(path) + value
    }

    static func method(_ path: String, arguments: UInt8, serialized: Bool = false, _ terms: [UInt8]...) -> [UInt8] {
        let body = name(path) + [arguments & 0b111 | (serialized ? 0b1000 : 0)] + terms.flatMap { $0 }
        return [0x14] + packageLength(body.count) + body
    }

    static func `if`(_ predicate: [UInt8], _ terms: [UInt8]...) -> [UInt8] {
        let body = predicate + terms.flatMap { $0 }
        return [0xA0] + packageLength(body.count) + body
    }

    static func `else`(_ terms: [UInt8]...) -> [UInt8] {
        let body = terms.flatMap { $0 }
        return [0xA1] + packageLength(body.count) + body
    }

    static func `return`(_ value: [UInt8]) -> [UInt8] { [0xA4] + value }
    static func notify(_ object: [UInt8], _ value: [UInt8]) -> [UInt8] { [0x86] + object + value }
    static func store(_ source: [UInt8], into target: [UInt8]) -> [UInt8] { [0x70] + source + target }
    static func and(_ left: [UInt8], _ right: [UInt8], into target: [UInt8]) -> [UInt8] {
        [0x7B] + left + right + target
    }
    static func or(_ left: [UInt8], _ right: [UInt8], into target: [UInt8]) -> [UInt8] {
        [0x7D] + left + right + target
    }
    static func add(_ left: [UInt8], _ right: [UInt8], into target: [UInt8]) -> [UInt8] {
        [0x72] + left + right + target
    }
    static func equal(_ left: [UInt8], _ right: [UInt8]) -> [UInt8] { [0x93] + left + right }
    static func lessThan(_ left: [UInt8], _ right: [UInt8]) -> [UInt8] { [0x95] + left + right }
    static func not(_ operand: [UInt8]) -> [UInt8] { [0x92] + operand }
    static func derefOf(_ reference: [UInt8]) -> [UInt8] { [0x83] + reference }
    static func call(_ path: String, _ arguments: [UInt8]...) -> [UInt8] { name(path) + arguments.flatMap { $0 } }
    static func argument(_ index: UInt8) -> [UInt8] { [0x68 + index] }
    static func local(_ index: UInt8) -> [UInt8] { [0x60 + index] }
    // A target that keeps nothing: the operation only gives its result.
    static let nullName: [UInt8] = [0x00]

    // A reference to an element of a package, a buffer or a string, as a target or an operand.
    static func index(_ source: [UInt8], _ position: [UInt8]) -> [UInt8] {
        [0x88] + source + position + nullName
    }

    static func operationRegion(_ path: String, systemMemory base: UInt64, length: UInt64) -> [UInt8] {
        operationRegion(path, systemMemory: integer(base), length: integer(length))
    }

    // A region whose place a method works out when it runs.
    static func operationRegion(_ path: String, systemMemory base: [UInt8], length: [UInt8]) -> [UInt8] {
        [0x5B, 0x80] + name(path) + [0x00] + base + length
    }

    enum FieldAccess: UInt8 {
        case any = 0x00
        case byte = 0x01
        case dword = 0x03
    }

    enum FieldUpdate: UInt8 {
        case preserve = 0x00
        case writeAsZeros = 0x40
    }

    // A field of 32-bit units, each read and written whole and without the global lock (DWordAcc, NoLock).
    static func field(_ region: String, update: FieldUpdate, _ units: [String]) -> [UInt8] {
        field(region, access: .dword, update: update, units.map { ($0, 32) })
    }

    // Named fields of the given lengths in bits, one after the other, without the global lock.
    static func field(_ region: String, access: FieldAccess, update: FieldUpdate, _ elements: [(String, Int)])
        -> [UInt8]
    {
        let body =
            name(region) + [access.rawValue | update.rawValue] + elements.flatMap { name($0.0) + fieldLength($0.1) }
        return [0x5B, 0x81] + packageLength(body.count) + body
    }

    // A field element's length in bits, as a PkgLength that does not count itself.
    private static func fieldLength(_ bits: Int) -> [UInt8] {
        precondition(bits < 1 << 12, "fields here are shorter than 4096 bits")
        return bits < 0x40 ? [UInt8(bits)] : [0x40 | UInt8(bits & 0xF), UInt8(bits >> 4)]
    }

    static func createDWordField(_ source: [UInt8], at byteIndex: UInt64, named path: String) -> [UInt8] {
        [0x8A] + source + integer(byteIndex) + name(path)
    }

    // A compressed EISA ID such as PNP0A08: three letters of five bits, then four hex digits.
    static func eisaID(_ id: String) -> [UInt8] {
        let characters = Array(id.utf8)
        precondition(characters.count == 7, "EISA IDs have 7 characters")
        let letters = characters[0..<3].map { UInt32($0 - 0x40) & 0x1F }
        let product = UInt32(String(decoding: characters[3...], as: UTF8.self), radix: 16) ?? 0
        let value = letters[0] << 26 | letters[1] << 21 | letters[2] << 16 | product
        return integer(UInt64(value.byteSwapped))
    }

    // ToUUID (19.6.142).
    static func uuid(_ text: String) -> [UInt8] {
        guard let uuid = UUID(uuidString: text) else { preconditionFailure("\(text) is not a UUID") }
        return buffer(uuid.mixedEndianBytes)
    }

    // A ResourceTemplate: the descriptors and an end tag without a checksum (6.4.2.9).
    static func resources(_ descriptors: [UInt8]...) -> [UInt8] {
        buffer(descriptors.flatMap { $0 } + [0x79, 0x00])
    }

    static func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian, Array.init)
    }
}

// Resource descriptors (ACPI 6.5, 6.4).
enum ResourceDescriptor {
    static func memory32Fixed(base: UInt64, length: UInt64) -> [UInt8] {
        [0x86, 0x09, 0x00, 0x01] + AML.bytes(UInt32(base)) + AML.bytes(UInt32(length))
    }

    // An active-high, exclusive interrupt the device consumes, level-triggered unless asked otherwise.
    static func interrupt(_ gsi: UInt32, edgeTriggered: Bool = false) -> [UInt8] {
        [0x89] + AML.bytes(UInt16(6)) + [edgeTriggered ? 0x03 : 0x01, 0x01] + AML.bytes(gsi)
    }

    // The address space descriptors below are produced by a bridge, with fixed minimum and maximum.
    static func busNumbers(_ range: ClosedRange<UInt16>) -> [UInt8] {
        [0x88] + AML.bytes(UInt16(13)) + [0x02, 0x0C, 0x00] + AML.bytes(UInt16(0))
            + AML.bytes(range.lowerBound) + AML.bytes(range.upperBound) + AML.bytes(UInt16(0))
            + AML.bytes(UInt16(range.count))
    }

    // Read-write, non-cacheable memory.
    static func memory(base: UInt64, length: UInt64) -> [UInt8] {
        addressSpace(type: 0, typeFlags: 0x01, base: base, length: length, translation: 0)
    }

    // The same, with 64-bit addresses (6.4.3.5.1), for a window above 4 GiB.
    static func memory64(base: UInt64, length: UInt64) -> [UInt8] {
        [0x8A] + AML.bytes(UInt16(43)) + [0, 0x0C, 0x01] + AML.bytes(UInt64(0)) + AML.bytes(base)
            + AML.bytes(base + length - 1) + AML.bytes(UInt64(0)) + AML.bytes(length)
    }

    // I/O ports that the CPU reaches as memory at `translation` on (TypeTranslation, entire range).
    static func translatedPorts(length: UInt64, translation: UInt64) -> [UInt8] {
        addressSpace(type: 1, typeFlags: 0x13, base: 0, length: length, translation: translation)
    }

    private static func addressSpace(type: UInt8, typeFlags: UInt8, base: UInt64, length: UInt64, translation: UInt64)
        -> [UInt8]
    {
        [0x87] + AML.bytes(UInt16(23)) + [type, 0x0C, typeFlags] + AML.bytes(UInt32(0)) + AML.bytes(UInt32(base))
            + AML.bytes(UInt32(base + length - 1)) + AML.bytes(UInt32(translation)) + AML.bytes(UInt32(length))
    }
}
