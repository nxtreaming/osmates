import Foundation

// Ethernet frames for the network device's tests, with checksums computed here, apart from the device's own code.
enum TestFrames {
    static let guest: [UInt8] = [0x02, 0x05, 0xA7, 0x00, 0x00, 0x01]
    static let gateway: [UInt8] = [0x02, 0x05, 0xA7, 0x00, 0x00, 0xFE]

    struct TCP {
        var sequence: UInt32 = 1000
        var flags: UInt8 = 0x10
        // Options, a multiple of 4 bytes: 12 are a timestamp's, as Linux and Windows send them.
        var options: [UInt8] = []
        var payload: [UInt8] = []
    }

    static func payload(_ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 8) }
    }

    static let timestamp: [UInt8] = [1, 1, 8, 10, 0, 0, 0, 1, 0, 0, 0, 2]

    // An IPv4 or IPv6 frame with a TCP segment, and a VLAN tag if asked; `checksum` false leaves the pseudo-header's
    // sum in the TCP checksum, as a driver does for NEEDS_CSUM.
    static func tcp(_ segment: TCP, ipv6: Bool = false, tagged: Bool = false, checksum: Bool = true) -> [UInt8] {
        var tcp = be16(40000) + be16(80) + be32(segment.sequence) + be32(77)
        tcp += [UInt8((20 + segment.options.count) / 4) << 4, segment.flags] + be16(65535) + [0, 0, 0, 0]
        tcp += segment.options
        tcp += segment.payload
        return frame(transport: tcp, protocol: 6, checksumAt: 16, ipv6: ipv6, tagged: tagged, checksum: checksum)
    }

    static func udp(_ payload: [UInt8], ipv6: Bool = false, checksum: Bool = true) -> [UInt8] {
        let udp = be16(5353) + be16(53) + be16(UInt16(8 + payload.count)) + [0, 0] + payload
        return frame(transport: udp, protocol: 17, checksumAt: 6, ipv6: ipv6, tagged: false, checksum: checksum)
    }

    // The first fragment of a UDP datagram larger than this, with the pseudo-header's sum of the whole datagram.
    static func udpFragment(_ payload: [UInt8], datagramLength: Int) -> [UInt8] {
        let udp = be16(5353) + be16(53) + be16(UInt16(datagramLength)) + [0, 0] + payload
        var frame = frame(transport: udp, protocol: 17, checksumAt: 6, ipv6: false, tagged: false, checksum: false)
        // More fragments.
        frame[14 + 6] = 0x20
        frame.replaceSubrange(14 + 10..<14 + 12, with: [0, 0])
        frame.replaceSubrange(14 + 10..<14 + 12, with: be16(~fold(sum(Array(frame[14..<34])))))
        let pseudo = sum([10, 0, 2, 15, 10, 0, 2, 2]) + 17 + UInt32(datagramLength)
        frame.replaceSubrange(34 + 6..<34 + 8, with: be16(fold(pseudo)))
        return frame
    }

    private static func frame(
        transport: [UInt8], protocol number: UInt8, checksumAt field: Int, ipv6: Bool, tagged: Bool, checksum: Bool
    ) -> [UInt8] {
        var ethernet = gateway + guest
        if tagged { ethernet += [0x81, 0x00, 0x00, 0x05] }
        ethernet += ipv6 ? [0x86, 0xDD] : [0x08, 0x00]
        let source: [UInt8] = ipv6 ? [0xFD, 0] + [UInt8](repeating: 0, count: 13) + [1] : [10, 0, 2, 2]
        let destination: [UInt8] = ipv6 ? [0xFD, 0] + [UInt8](repeating: 0, count: 13) + [15] : [10, 0, 2, 15]
        var ip: [UInt8]
        if ipv6 {
            ip = [0x60, 0, 0, 0] + be16(UInt16(transport.count)) + [number, 64] + source + destination
        } else {
            ip = [0x45, 0] + be16(UInt16(20 + transport.count)) + be16(0x1234) + [0x40, 0, 64, number, 0, 0]
            ip += source + destination
            ip.replaceSubrange(10..<12, with: be16(~fold(sum(ip))))
        }
        var transport = transport
        let pseudo =
            sum(source + destination) + UInt32(number)
            + UInt32(transport.count)
        let value = checksum ? ~fold(pseudo + sum(transport)) : fold(pseudo)
        transport.replaceSubrange(field..<field + 2, with: be16(value))
        return ethernet + ip + transport
    }

    // Whether a frame's IPv4 header checksum and TCP or UDP checksum are right.
    static func checksumsHold(_ frame: [UInt8]) -> Bool {
        var network = 14
        if frame[12] == 0x81 { network = 18 }
        let ipv6 = frame[network - 2] == 0x86
        let headerLength = ipv6 ? 40 : Int(frame[network] & 0x0F) * 4
        if !ipv6, fold(sum(Array(frame[network..<network + headerLength]))) != 0xFFFF { return false }
        let number = frame[network + (ipv6 ? 6 : 9)]
        let addresses = ipv6 ? Array(frame[network + 8..<network + 40]) : Array(frame[network + 12..<network + 20])
        let transport = Array(frame[(network + headerLength)...])
        return fold(sum(addresses) + UInt32(number) + UInt32(transport.count) + sum(transport)) == 0xFFFF
    }

    static func sum(_ bytes: [UInt8]) -> UInt32 {
        stride(from: 0, to: bytes.count, by: 2).reduce(0) { total, index in
            total + (UInt32(bytes[index]) << 8 | (index + 1 < bytes.count ? UInt32(bytes[index + 1]) : 0))
        }
    }

    static func fold(_ value: UInt32) -> UInt16 {
        var value = value
        while value > 0xFFFF { value = (value & 0xFFFF) + (value >> 16) }
        return UInt16(value)
    }

    static func be16(_ value: UInt16) -> [UInt8] { [UInt8(value >> 8), UInt8(value & 0xFF)] }
    static func be32(_ value: UInt32) -> [UInt8] { be16(UInt16(value >> 16)) + be16(UInt16(value & 0xFFFF)) }
    static func read16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
    }
    static func read32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(read16(bytes, offset)) << 16 | UInt32(read16(bytes, offset + 2))
    }

    // struct virtio_net_hdr's twelve bytes.
    static func header(
        flags: UInt8 = 0, gso: UInt8 = 0, headerLength: UInt16 = 0, segmentSize: UInt16 = 0, start: UInt16 = 0,
        offset: UInt16 = 0
    ) -> [UInt8] {
        [flags, gso] + [headerLength, segmentSize, start, offset, 0].flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
    }
}
