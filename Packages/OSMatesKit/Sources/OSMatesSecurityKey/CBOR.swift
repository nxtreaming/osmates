import Foundation

// A CBOR data item (RFC 8949) as CTAP 2.1 uses it: no tags, no indefinite lengths, and maps whose keys are integers or
// text. The encoder writes the CTAP2 canonical form and the decoder takes nothing else (CTAP 2.1, 8).
public indirect enum CBOR: Hashable, Sendable {
    case unsigned(UInt64)
    // The value -1 - n, as major type 1 holds it.
    case negative(UInt64)
    case bytes(Data)
    case text(String)
    case array([CBOR])
    case map(CBORMap)
    case bool(Bool)
    case null
    // A float a platform sent in a member this key ignores: its bits and its width in bytes, 2, 4 or 8, which the
    // canonical form keeps.
    case float(bits: UInt64, width: Int)

    public init(_ value: Int) {
        self = value >= 0 ? .unsigned(UInt64(value)) : .negative(UInt64(-(value + 1)))
    }

    public var integer: Int? {
        switch self {
        case .unsigned(let value) where value <= UInt64(Int.max): Int(value)
        case .negative(let value) where value <= UInt64(Int.max): -1 - Int(value)
        default: nil
        }
    }

    public var unsigned: UInt64? {
        if case .unsigned(let value) = self { value } else { nil }
    }

    public var bytes: Data? {
        if case .bytes(let value) = self { value } else { nil }
    }

    public var text: String? {
        if case .text(let value) = self { value } else { nil }
    }

    public var array: [CBOR]? {
        if case .array(let value) = self { value } else { nil }
    }

    public var map: CBORMap? {
        if case .map(let value) = self { value } else { nil }
    }

    public var bool: Bool? {
        if case .bool(let value) = self { value } else { nil }
    }
}

// Entries in the canonical order, without a duplicate key.
public struct CBORMap: Hashable, Sendable, ExpressibleByDictionaryLiteral, ExpressibleByArrayLiteral {
    public struct Entry: Hashable, Sendable {
        public var key: CBOR
        public var value: CBOR
    }

    public private(set) var entries: [Entry]

    public init(_ pairs: [(CBOR, CBOR)]) {
        var entries: [Entry] = []
        for (key, value) in pairs {
            if let index = entries.firstIndex(where: { $0.key == key }) {
                entries[index].value = value
            } else {
                entries.append(Entry(key: key, value: value))
            }
        }
        self.entries = entries.sorted { CBOREncoder.precedes($0.key, $1.key) }
    }

    public init(dictionaryLiteral elements: (CBOR, CBOR)...) {
        self.init(elements)
    }

    // Pairs in any order, as `[(1, 2), ("id", .bytes(id))]`.
    public init(arrayLiteral elements: (CBOR, CBOR)...) {
        self.init(elements)
    }

    // Already canonical: the decoder checked the order.
    init(canonical entries: [Entry]) {
        self.entries = entries
    }

    public subscript(key: CBOR) -> CBOR? {
        entries.first { $0.key == key }?.value
    }

    public subscript(key: Int) -> CBOR? {
        self[CBOR(key)]
    }

    public subscript(key: String) -> CBOR? {
        self[.text(key)]
    }

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }
}

extension CBOR: ExpressibleByIntegerLiteral, ExpressibleByStringLiteral, ExpressibleByBooleanLiteral {
    public init(integerLiteral value: Int) {
        self.init(value)
    }

    public init(stringLiteral value: String) {
        self = .text(value)
    }

    public init(booleanLiteral value: Bool) {
        self = .bool(value)
    }
}

public enum CBOREncoder {
    public static func encode(_ value: CBOR) -> Data {
        var out = Data()
        write(value, to: &out)
        return out
    }

    private static func write(_ value: CBOR, to out: inout Data) {
        switch value {
        case .unsigned(let number): head(0, number, to: &out)
        case .negative(let number): head(1, number, to: &out)
        case .bytes(let bytes):
            head(2, UInt64(bytes.count), to: &out)
            out.append(bytes)
        case .text(let text):
            let utf8 = Data(text.utf8)
            head(3, UInt64(utf8.count), to: &out)
            out.append(utf8)
        case .array(let items):
            head(4, UInt64(items.count), to: &out)
            for item in items { write(item, to: &out) }
        case .map(let map):
            head(5, UInt64(map.count), to: &out)
            for entry in map.entries {
                write(entry.key, to: &out)
                write(entry.value, to: &out)
            }
        case .bool(let flag): out.append(flag ? 0xF5 : 0xF4)
        case .null: out.append(0xF6)
        case .float(let bits, let width):
            let size = [2, 4, 8].first { $0 >= width } ?? 8
            out.append(size == 2 ? 0xF9 : size == 4 ? 0xFA : 0xFB)
            out.append(contentsOf: bigEndian(bits, bytes: size))
        }
    }

    // The shortest argument, as the canonical form requires (CTAP 2.1, 8).
    static func head(_ major: UInt8, _ argument: UInt64, to out: inout Data) {
        let type = major << 5
        switch argument {
        case 0..<24: out.append(type | UInt8(argument))
        case 24...0xFF: out.append(contentsOf: [type | 24, UInt8(argument)])
        case 0x100...0xFFFF:
            out.append(type | 25)
            out.append(contentsOf: bigEndian(argument, bytes: 2))
        case 0x1_0000...0xFFFF_FFFF:
            out.append(type | 26)
            out.append(contentsOf: bigEndian(argument, bytes: 4))
        default:
            out.append(type | 27)
            out.append(contentsOf: bigEndian(argument, bytes: 8))
        }
    }

    private static func bigEndian(_ value: UInt64, bytes: Int) -> [UInt8] {
        (0..<bytes).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }

    // CTAP 2.1, 8: lower major type first, then the shorter encoding, then bytewise; for the key types CTAP uses that
    // is the bytewise order of the canonical encodings.
    static func precedes(_ first: CBOR, _ second: CBOR) -> Bool {
        encode(first).lexicographicallyPrecedes(encode(second))
    }
}

public enum CBORDecodingError: Error, Equatable, Sendable {
    // Not well formed, not canonical, too deep, or with bytes after the item: CTAP2_ERR_INVALID_CBOR.
    case invalid
    // A tag, an indefinite length, or another kind CTAP does not use.
    case unsupported
}

public enum CBORDecoder {
    // Maps and arrays inside one another, at most (CTAP 2.1, 8).
    public static let depthLimit = 4
    // A text or byte string, or a container's count, larger than any message the key takes.
    public static let lengthLimit = 1 << 16

    public static func decode(_ data: Data) throws(CBORDecodingError) -> CBOR {
        var reader = Reader(bytes: [UInt8](data))
        let value = try reader.item(depth: 0)
        guard reader.offset == reader.bytes.count else { throw .invalid }
        return value
    }

    private struct Reader {
        let bytes: [UInt8]
        var offset = 0

        mutating func byte() throws(CBORDecodingError) -> UInt8 {
            guard offset < bytes.count else { throw .invalid }
            defer { offset += 1 }
            return bytes[offset]
        }

        mutating func take(_ count: Int) throws(CBORDecodingError) -> ArraySlice<UInt8> {
            guard count >= 0, count <= bytes.count - offset else { throw .invalid }
            defer { offset += count }
            return bytes[offset..<(offset + count)]
        }

        // The argument of a head whose additional information is `info`, rejected unless it is the shortest form.
        mutating func argument(_ info: UInt8) throws(CBORDecodingError) -> UInt64 {
            switch info {
            case 0..<24: return UInt64(info)
            case 24:
                let value = UInt64(try byte())
                guard value >= 24 else { throw .invalid }
                return value
            case 25:
                let value = try number(2)
                guard value > 0xFF else { throw .invalid }
                return value
            case 26:
                let value = try number(4)
                guard value > 0xFFFF else { throw .invalid }
                return value
            case 27:
                let value = try number(8)
                guard value > 0xFFFF_FFFF else { throw .invalid }
                return value
            case 31: throw .unsupported
            default: throw .invalid
            }
        }

        mutating func number(_ count: Int) throws(CBORDecodingError) -> UInt64 {
            try take(count).reduce(0) { $0 << 8 | UInt64($1) }
        }

        mutating func length(_ info: UInt8) throws(CBORDecodingError) -> Int {
            let value = try argument(info)
            guard value <= UInt64(lengthLimit) else { throw .invalid }
            return Int(value)
        }

        mutating func item(depth: Int) throws(CBORDecodingError) -> CBOR {
            let initial = try byte()
            let major = initial >> 5
            let info = initial & 0x1F
            switch major {
            case 0: return .unsigned(try argument(info))
            case 1: return .negative(try argument(info))
            case 2: return .bytes(Data(try take(try length(info))))
            case 3:
                guard let text = String(validating: try take(try length(info)), as: UTF8.self) else { throw .invalid }
                return .text(text)
            case 4:
                guard depth < depthLimit else { throw .invalid }
                let count = try length(info)
                // Each item takes a byte at least, so a count beyond the bytes left is not well formed.
                guard count <= bytes.count - offset else { throw .invalid }
                var items: [CBOR] = []
                items.reserveCapacity(count)
                for _ in 0..<count { items.append(try item(depth: depth + 1)) }
                return .array(items)
            case 5:
                guard depth < depthLimit else { throw .invalid }
                let count = try length(info)
                guard count <= (bytes.count - offset) / 2 else { throw .invalid }
                var entries: [CBORMap.Entry] = []
                var previous: ArraySlice<UInt8>?
                for _ in 0..<count {
                    let start = offset
                    let key = try item(depth: depth + 1)
                    switch key {
                    case .unsigned, .negative, .text: break
                    default: throw .unsupported
                    }
                    let encoded = bytes[start..<offset]
                    // Sorted and without a duplicate, which the decoder SHOULD reject (CTAP 2.1, 8).
                    if let previous, !previous.lexicographicallyPrecedes(encoded) { throw .invalid }
                    previous = encoded
                    entries.append(CBORMap.Entry(key: key, value: try item(depth: depth + 1)))
                }
                return .map(CBORMap(canonical: entries))
            case 6: throw .unsupported
            default:
                switch info {
                case 20: return .bool(false)
                case 21: return .bool(true)
                case 22: return .null
                case 25: return .float(bits: try number(2), width: 2)
                case 26: return .float(bits: try number(4), width: 4)
                case 27: return .float(bits: try number(8), width: 8)
                default: throw .unsupported
                }
            }
        }
    }
}
