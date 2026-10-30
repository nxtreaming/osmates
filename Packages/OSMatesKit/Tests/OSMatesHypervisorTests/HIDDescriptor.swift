@testable import OSMatesHypervisor

// The main items of a HID report descriptor with the state each one has, read item by item (HID 1.11, 6.2.2).
struct HIDDescriptor {
    enum Kind: Hashable {
        case input, output, feature
    }

    struct Field: Hashable {
        var kind: Kind
        var usages: [UInt32]
        var logical: ClosedRange<Int>
        var physical: ClosedRange<Int>
        var size: Int
        var count: Int
        var reportID: Int
        var flags: Int
        // The types of the collections around it, outermost first: 0 physical, 1 application, 2 logical.
        var collections: [Int]
        // The innermost collection, by its place in the descriptor.
        var collection: Int

        var isConstant: Bool { flags & 1 != 0 }
        var isRelative: Bool { flags & 4 != 0 }
    }

    static let wheel: UInt32 = 0x0001_0038
    static let resolutionMultiplier: UInt32 = 0x0001_0048
    static let acPan: UInt32 = 0x000C_0238
    static let x: UInt32 = 0x0001_0030
    static let y: UInt32 = 0x0001_0031

    var fields: [Field] = []

    init(_ bytes: [UInt8]) {
        var page: UInt32 = 0
        var (logicalMin, logicalMax, physicalMin, physicalMax) = (0, 0, 0, 0)
        var (size, count, reportID) = (0, 0, 0)
        var usages: [UInt32] = []
        var collections: [(type: Int, number: Int)] = []
        var opened = 0
        var index = 0
        while index < bytes.count {
            let prefix = bytes[index]
            let length = [0, 1, 2, 4][Int(prefix & 0x03)]
            let data = Array(bytes[index + 1..<min(index + 1 + length, bytes.count)])
            let unsigned = data.reversed().reduce(0) { $0 << 8 | Int($1) }
            let signed = data.last.map { $0 & 0x80 != 0 ? unsigned - (1 << (8 * length)) : unsigned } ?? 0
            let kind: Kind? =
                switch prefix & 0xFC {
                case 0x80: .input
                case 0x90: .output
                case 0xB0: .feature
                default: nil
                }
            if let kind {
                fields.append(
                    Field(
                        kind: kind, usages: usages, logical: logicalMin...max(logicalMin, logicalMax),
                        physical: physicalMin...max(physicalMin, physicalMax), size: size, count: count,
                        reportID: reportID, flags: unsigned, collections: collections.map(\.type),
                        collection: collections.last?.number ?? 0))
                usages = []
            }
            switch prefix & 0xFC {
            case 0x04: page = UInt32(unsigned)
            case 0x14: logicalMin = signed
            case 0x24: logicalMax = signed
            case 0x34: physicalMin = signed
            case 0x44: physicalMax = signed
            case 0x74: size = unsigned
            case 0x94: count = unsigned
            case 0x84: reportID = unsigned
            case 0x08: usages.append(length == 4 ? UInt32(unsigned) : page << 16 | UInt32(unsigned))
            case 0xA0:
                opened += 1
                collections.append((unsigned, opened))
                usages = []
            case 0xC0: _ = collections.popLast()
            default: break
            }
            index += 1 + length
        }
    }

    func bits(of kind: Kind, report id: Int) -> Int {
        fields.filter { $0.kind == kind && $0.reportID == id }.reduce(0) { $0 + $1.size * $1.count }
    }

    func field(_ usage: UInt32, _ kind: Kind) -> Field? {
        fields.first { $0.kind == kind && $0.usages.contains(usage) }
    }
}
