import Foundation

// Which offsets of the host-visible region hold which blob's memory: whole pages of the region, inside, none overlapping.
struct GPUMappedRanges: Equatable, Sendable {
    enum Refusal: Error, Equatable, CustomStringConvertible {
        // An offset or a size off the region's pages, as a guest before Linux 7.2 places blobs on its own 4 KiB ones
        // where the region's are the Mac's 16 KiB.
        case unaligned
        case outside
        case overlaps(UInt32)
        case empty

        var description: String {
            switch self {
            case .unaligned: "off the region's pages"
            case .outside: "past the region's end"
            case .overlaps(let resource): "over resource \(resource)'s memory"
            case .empty: "empty"
            }
        }
    }

    struct Entry: Equatable, Sendable {
        var start: UInt64
        var end: UInt64
        var resource: UInt32
    }

    let size: UInt64
    let alignment: UInt64
    // By start.
    private(set) var entries: [Entry] = []
    private(set) var bytes: UInt64 = 0

    init(size: UInt64, alignment: UInt64 = UInt64(GPUProtocol.blobAlignment)) {
        self.size = size
        self.alignment = alignment
    }

    var resources: [UInt32] { entries.map(\.resource) }

    func range(of resource: UInt32) -> Range<UInt64>? {
        entries.first { $0.resource == resource }.map { $0.start..<$0.end }
    }

    // Why `length` bytes at `offset` cannot be mapped; nil when they can.
    func refusal(offset: UInt64, length: UInt64) -> Refusal? {
        guard length > 0 else { return .empty }
        guard offset % alignment == 0, length % alignment == 0 else { return .unaligned }
        guard offset <= size, length <= size - offset else { return .outside }
        let index = firstIndex(endingAfter: offset)
        if index < entries.count, entries[index].start < offset + length {
            return .overlaps(entries[index].resource)
        }
        return nil
    }

    mutating func insert(resource: UInt32, offset: UInt64, length: UInt64) throws(Refusal) {
        if let refusal = refusal(offset: offset, length: length) { throw refusal }
        entries.insert(
            Entry(start: offset, end: offset + length, resource: resource), at: firstIndex(endingAfter: offset))
        bytes += length
    }

    @discardableResult
    mutating func remove(resource: UInt32) -> Range<UInt64>? {
        guard let index = entries.firstIndex(where: { $0.resource == resource }) else { return nil }
        let entry = entries.remove(at: index)
        bytes -= entry.end - entry.start
        return entry.start..<entry.end
    }

    mutating func removeAll() {
        entries.removeAll()
        bytes = 0
    }

    // The first entry that ends past `offset`; entries never overlap, so their ends are in order too.
    private func firstIndex(endingAfter offset: UInt64) -> Int {
        var low = 0
        var high = entries.count
        while low < high {
            let middle = (low + high) / 2
            if entries[middle].end <= offset {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low
    }
}
