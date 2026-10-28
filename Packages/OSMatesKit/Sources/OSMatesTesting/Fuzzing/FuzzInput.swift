// A structured input read from the front: a byte picks an operation, the next bytes are its arguments.
// An exhausted input reads zeros, so every program ends.
public struct FuzzInput {
    private let bytes: [UInt8]
    public private(set) var position = 0

    public init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    public init(_ buffer: UnsafeRawBufferPointer) {
        self.init(Array(buffer))
    }

    public var isExhausted: Bool { position >= bytes.count }
    public var remaining: Int { max(0, bytes.count - position) }

    public mutating func byte() -> UInt8 {
        guard position < bytes.count else { return 0 }
        defer { position += 1 }
        return bytes[position]
    }

    // Little-endian.
    public mutating func integer<T: FixedWidthInteger>(_ type: T.Type = T.self) -> T {
        var value: T = 0
        for index in 0..<MemoryLayout<T>.size {
            value |= T(truncatingIfNeeded: byte()) << (index * 8)
        }
        return value
    }

    // In 0..<count, from one byte for up to 256 choices, else from two, four or eight.
    public mutating func choice(_ count: Int) -> Int {
        precondition(count > 0)
        switch count {
        case ...256: return Int(byte()) % count
        case ...65536: return Int(integer(UInt16.self)) % count
        case ...Int(UInt32.max): return Int(integer(UInt32.self) % UInt32(count))
        default: return Int(integer(UInt64.self) % UInt64(count))
        }
    }

    public mutating func flag() -> Bool {
        byte() & 1 != 0
    }

    // A two-byte length, then that many bytes, at most `limit` and what is left.
    public mutating func bytes(upTo limit: Int) -> [UInt8] {
        let count = min(Int(integer(UInt16.self)), limit, remaining)
        defer { position += count }
        return Array(bytes[position..<position + count])
    }

    public mutating func rest() -> [UInt8] {
        defer { position = bytes.count }
        return Array(bytes[min(position, bytes.count)...])
    }

    // Patches of up to 16 bytes, each in one of `regions` of `base`, until the input ends; `base` keeps its length.
    public mutating func patch(_ base: inout [UInt8], regions: [Range<Int>]) {
        let regions = regions.map { $0.clamped(to: 0..<base.count) }.filter { !$0.isEmpty }
        guard !regions.isEmpty else { return }
        while !isExhausted {
            let region = regions[choice(regions.count)]
            let offset = region.lowerBound + Int(integer(UInt32.self) % UInt32(region.count))
            let values = (0...Int(byte() % 16)).map { _ in byte() }
            for (index, value) in zip(offset..<region.upperBound, values) {
                base[index] = value
            }
        }
    }
}

// The bytes a FuzzInput reads back as they were written: how a target's seeds are made.
public struct FuzzProgram {
    public private(set) var bytes: [UInt8] = []

    public init() {}

    public mutating func byte(_ value: UInt8) {
        bytes.append(value)
    }

    public mutating func integer<T: FixedWidthInteger>(_ value: T) {
        for index in 0..<MemoryLayout<T>.size {
            bytes.append(UInt8(truncatingIfNeeded: value >> (index * 8)))
        }
    }

    public mutating func choice(_ value: Int, of count: Int) {
        precondition((0..<count).contains(value))
        switch count {
        case ...256: byte(UInt8(value))
        case ...65536: integer(UInt16(value))
        case ...Int(UInt32.max): integer(UInt32(value))
        default: integer(UInt64(value))
        }
    }

    public mutating func flag(_ value: Bool) {
        byte(value ? 1 : 0)
    }

    public mutating func bytes(_ value: [UInt8]) {
        precondition(value.count <= Int(UInt16.max))
        integer(UInt16(value.count))
        bytes.append(contentsOf: value)
    }

    public mutating func rest(_ value: [UInt8]) {
        bytes.append(contentsOf: value)
    }

    public mutating func patch(region: Int, of count: Int, offset: Int, _ values: [UInt8]) {
        precondition((1...16).contains(values.count))
        choice(region, of: count)
        integer(UInt32(offset))
        byte(UInt8(values.count - 1))
        bytes.append(contentsOf: values)
    }
}
