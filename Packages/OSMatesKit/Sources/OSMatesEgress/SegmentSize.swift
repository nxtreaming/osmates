// A SYN's MSS option (RFC 9293 3.7.1), clamped to a route's MTU as PPPoE routers do (RFC 6691 2).
enum SegmentSize {
    // RFC 791's and RFC 8200 5's smallest MTUs: a route below them is a reading to leave alone.
    static func largest(mtu: Int, ipv6: Bool) -> UInt16? {
        guard mtu >= (ipv6 ? 1280 : 68) else { return nil }
        return UInt16(clamping: mtu - (ipv6 ? 60 : 40))
    }

    // None for a fragment or options that do not parse, which pass or drop as before.
    static func options(_ frame: UnsafeRawBufferPointer, _ ip: IPHeader) -> [(position: Int, value: UInt16)] {
        guard case .tcp(let tcp) = ip.transport, tcp.flags.contains(.syn), !ip.isFragment else { return [] }
        var found: [(position: Int, value: UInt16)] = []
        var cursor = ip.transportOffset + 20
        let end = ip.transportOffset + tcp.headerLength
        while cursor < end, let kind = frame.u8(cursor) {
            if kind == 0 { break }
            if kind == 1 {
                cursor += 1
                continue
            }
            guard let length = frame.u8(cursor + 1), length >= 2, cursor + Int(length) <= end else { return [] }
            if kind == 2 {
                guard length == 4, let value = frame.u16(cursor + 2) else { return [] }
                found.append((cursor + 2, value))
            }
            cursor += Int(length)
        }
        return found
    }

    // Never raises an option; the checksum follows the change (RFC 1624 3).
    @discardableResult
    static func clamp(_ frame: UnsafeMutableRawBufferPointer, _ ip: IPHeader, to limit: UInt16) -> Bool {
        let found = options(UnsafeRawBufferPointer(frame), ip)
        var changed = false
        for (position, value) in found where value > limit {
            replace(frame, at: position, with: limit, segment: ip.transportOffset)
            changed = true
        }
        return changed
    }

    // ~HC + ~m + m' over the segment's 16-bit words that hold the value: two when a lone NOP puts it at an odd offset.
    private static func replace(
        _ frame: UnsafeMutableRawBufferPointer, at position: Int, with value: UInt16, segment: Int
    ) {
        let bytes = UnsafeRawBufferPointer(frame)
        let start = position - (position - segment) % 2
        let end = position + 2 + (position - segment) % 2
        var sum = UInt32(~(bytes.u16(segment + 16) ?? 0))
        for index in stride(from: start, to: end, by: 2) {
            sum &+= UInt32(~(bytes.u16(index) ?? 0))
        }
        frame.store(value, at: position)
        frame.store(Checksum.fold(Checksum.sum(bytes, from: start, to: end, initial: sum)), at: segment + 16)
    }
}
