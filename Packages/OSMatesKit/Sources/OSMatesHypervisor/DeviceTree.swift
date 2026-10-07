import Foundation

// A flattened device tree (devicetree.org specification, version 17), which tells the firmware what the machine
// has.
final class DeviceTreeNode {
    let name: String
    private(set) var properties: [(name: String, value: Data)] = []
    private(set) var children: [DeviceTreeNode] = []

    init(_ name: String) {
        self.name = name
    }

    @discardableResult
    func child(_ name: String) -> DeviceTreeNode {
        let node = DeviceTreeNode(name)
        children.append(node)
        return node
    }

    func set(_ name: String, _ value: Data) {
        properties.append((name, value))
    }

    func set(_ name: String) {
        set(name, Data())
    }

    func set(_ name: String, cells: [UInt32]) {
        set(name, cells.reduce(into: Data()) { data, cell in data.append(contentsOf: cell.bigEndianBytes) })
    }

    func set(_ name: String, strings: [String]) {
        set(name, strings.reduce(into: Data()) { data, text in data.append(contentsOf: Array(text.utf8) + [0]) })
    }

    func set(_ name: String, string: String) {
        set(name, strings: [string])
    }

    // A (base, size) pair as two-cell numbers each.
    func set(_ name: String, regions: [(UInt64, UInt64)]) {
        set(
            name,
            cells: regions.flatMap {
                [UInt32($0.0 >> 32), UInt32($0.0 & 0xFFFF_FFFF), UInt32($0.1 >> 32), UInt32($0.1 & 0xFFFF_FFFF)]
            })
    }

    func encoded() -> Data {
        var structure = Data()
        var strings = Data()
        var offsets: [String: UInt32] = [:]
        func offset(of name: String) -> UInt32 {
            if let known = offsets[name] { return known }
            let position = UInt32(strings.count)
            strings.append(contentsOf: Array(name.utf8) + [0])
            offsets[name] = position
            return position
        }
        func pad(_ data: inout Data) {
            data.append(Data(count: (4 - data.count % 4) % 4))
        }
        func write(_ node: DeviceTreeNode) {
            structure.append(contentsOf: UInt32(1).bigEndianBytes)
            structure.append(contentsOf: Array(node.name.utf8) + [0])
            pad(&structure)
            for property in node.properties {
                structure.append(contentsOf: UInt32(3).bigEndianBytes)
                structure.append(contentsOf: UInt32(property.value.count).bigEndianBytes)
                structure.append(contentsOf: offset(of: property.name).bigEndianBytes)
                structure.append(property.value)
                pad(&structure)
            }
            node.children.forEach(write)
            structure.append(contentsOf: UInt32(2).bigEndianBytes)
        }
        write(self)
        structure.append(contentsOf: UInt32(9).bigEndianBytes)

        let headerSize = 40
        let reservations = Data(count: 16)
        let structureOffset = headerSize + reservations.count
        let stringsOffset = structureOffset + structure.count
        let total = stringsOffset + strings.count
        var header = Data()
        for field in [
            0xD00D_FEED, total, structureOffset, stringsOffset, headerSize, 17, 16, 0, strings.count, structure.count,
        ] {
            header.append(contentsOf: UInt32(field).bigEndianBytes)
        }
        return header + reservations + structure + strings
    }
}

extension UInt32 {
    var bigEndianBytes: [UInt8] {
        withUnsafeBytes(of: bigEndian, Array.init)
    }
}
