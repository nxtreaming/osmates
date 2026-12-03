import Foundation

// Big-endian fields of a binary message, read once and checked: a read past the end is nil, never a trap.
public struct WireReader {
    private let bytes: Data
    private var offset: Int

    public init(_ bytes: Data) {
        self.bytes = bytes
        offset = bytes.startIndex
    }

    public var remaining: Int { bytes.endIndex - offset }
    public var isAtEnd: Bool { offset == bytes.endIndex }

    public mutating func uint8() -> UInt8? {
        guard remaining >= 1 else { return nil }
        defer { offset += 1 }
        return bytes[offset]
    }

    public mutating func uint16() -> UInt16? {
        unsigned(UInt16.self)
    }

    public mutating func uint32() -> UInt32? {
        unsigned(UInt32.self)
    }

    public mutating func uint64() -> UInt64? {
        unsigned(UInt64.self)
    }

    public mutating func bytes(_ count: Int) -> Data? {
        guard count >= 0, remaining >= count else { return nil }
        defer { offset += count }
        return Data(bytes[offset..<(offset + count)])
    }

    public mutating func rest() -> Data {
        defer { offset = bytes.endIndex }
        return Data(bytes[offset...])
    }

    private mutating func unsigned<Value: FixedWidthInteger & UnsignedInteger>(_: Value.Type) -> Value? {
        let size = MemoryLayout<Value>.size
        guard remaining >= size else { return nil }
        defer { offset += size }
        return bytes[offset..<(offset + size)].reduce(Value(0)) { ($0 << 8) | Value($1) }
    }
}

public struct WireWriter {
    public private(set) var bytes = Data()

    public init(capacity: Int = 64) {
        bytes.reserveCapacity(capacity)
    }

    public mutating func uint8(_ value: UInt8) {
        bytes.append(value)
    }

    public mutating func uint16(_ value: UInt16) {
        append(value)
    }

    public mutating func uint32(_ value: UInt32) {
        append(value)
    }

    public mutating func uint64(_ value: UInt64) {
        append(value)
    }

    public mutating func append(_ data: Data) {
        bytes.append(data)
    }

    private mutating func append<Value: FixedWidthInteger>(_ value: Value) {
        withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) }
    }
}
