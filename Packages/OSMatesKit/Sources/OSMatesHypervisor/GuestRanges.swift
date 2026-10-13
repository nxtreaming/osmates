// The guest memory a command's PRPs name, as the host addresses it.
struct GuestRanges: @unchecked Sendable {
    // Into guest RAM, which stays mapped until every controller is closed. The controller copies them only in the
    // command's reset generation (ADR-0052).
    private(set) var parts: [UnsafeMutableRawBufferPointer]

    init(_ parts: [UnsafeMutableRawBufferPointer] = []) {
        self.parts = parts
    }

    var count: Int { parts.reduce(0) { $0 + $1.count } }

    // Joins a range that starts where the last one ends.
    mutating func append(_ base: UnsafeMutableRawPointer, count: Int) {
        if let last = parts.last, let end = last.baseAddress?.advanced(by: last.count), end == base {
            parts[parts.count - 1] = UnsafeMutableRawBufferPointer(start: last.baseAddress, count: last.count + count)
        } else {
            parts.append(UnsafeMutableRawBufferPointer(start: base, count: count))
        }
    }

    func dropping(_ count: Int) -> GuestRanges {
        var left = count
        var rest: [UnsafeMutableRawBufferPointer] = []
        for part in parts {
            if left >= part.count {
                left -= part.count
                continue
            }
            rest.append(UnsafeMutableRawBufferPointer(rebasing: part[left...]))
            left = 0
        }
        return GuestRanges(rest)
    }

    // Copies the ranges, in order, into the start of `buffer`, which holds at least `count` bytes.
    func gather(into buffer: UnsafeMutableRawBufferPointer) {
        var offset = 0
        for part in parts {
            UnsafeMutableRawBufferPointer(rebasing: buffer[offset..<offset + part.count]).copyMemory(
                from: UnsafeRawBufferPointer(part))
            offset += part.count
        }
    }

    // Copies the start of `buffer`, which holds at least `count` bytes, into the ranges in order.
    func scatter(from buffer: UnsafeRawBufferPointer) {
        var offset = 0
        for part in parts {
            part.copyMemory(from: UnsafeRawBufferPointer(rebasing: buffer[offset..<offset + part.count]))
            offset += part.count
        }
    }
}
