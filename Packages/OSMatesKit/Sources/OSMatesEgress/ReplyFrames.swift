import Foundation

// RFC 1071's sum over bytes, with an IPv4 or IPv6 pseudo-header for a transport (RFC 9293 3.1, RFC 8200 8.1).
enum Checksum {
    static func sum(_ bytes: UnsafeRawBufferPointer, from start: Int, to end: Int, initial: UInt32 = 0) -> UInt32 {
        var sum = initial
        var index = start
        while index + 1 < end {
            sum &+= UInt32(bytes[index]) << 8 | UInt32(bytes[index + 1])
            index += 2
        }
        if index < end {
            sum &+= UInt32(bytes[index]) << 8
        }
        return sum
    }

    static func fold(_ sum: UInt32) -> UInt16 {
        var sum = sum
        while sum >> 16 != 0 { sum = (sum & 0xFFFF) &+ (sum >> 16) }
        return ~UInt16(truncatingIfNeeded: sum)
    }

    static func pseudoHeader(source: HostAddress, destination: HostAddress, protocolNumber: UInt8, length: Int)
        -> UInt32
    {
        var sum: UInt32 = 0
        func add(_ address: HostAddress) {
            switch address {
            case .v4(let value):
                sum &+= value >> 16
                sum &+= value & 0xFFFF
            case .v6(let bits):
                for word in [bits.high, bits.low] {
                    for shift in stride(from: 48, through: 0, by: -16) {
                        sum &+= UInt32(truncatingIfNeeded: word >> UInt64(shift) & 0xFFFF)
                    }
                }
            }
        }
        add(source)
        add(destination)
        sum &+= UInt32(protocolNumber)
        sum &+= UInt32(truncatingIfNeeded: length >> 16)
        sum &+= UInt32(truncatingIfNeeded: length & 0xFFFF)
        return sum
    }

    // Fills a frame's IPv4 header checksum and its transport's, whole, after an edit of addresses or ports.
    static func complete(_ frame: UnsafeMutableRawBufferPointer, _ header: IPHeader) {
        let bytes = UnsafeRawBufferPointer(frame)
        if case .v4 = header.source {
            frame[header.offset + 10] = 0
            frame[header.offset + 11] = 0
            let value = fold(sum(bytes, from: header.offset, to: header.offset + header.headerLength))
            frame.store(value, at: header.offset + 10)
        }
        guard !header.isLaterFragment else { return }
        let end = header.offset + header.totalLength
        let position: Int
        switch header.transport {
        case .tcp: position = header.transportOffset + 16
        case .udp: position = header.transportOffset + 6
        case .icmp: position = header.transportOffset + 2
        case .other: return
        }
        frame[position] = 0
        frame[position + 1] = 0
        let isICMPv4 = header.protocolNumber == IPProtocol.icmp
        let initial =
            isICMPv4
            ? 0
            : pseudoHeader(
                source: header.source, destination: header.destination, protocolNumber: header.protocolNumber,
                length: end - header.transportOffset)
        var value = fold(sum(bytes, from: header.transportOffset, to: end, initial: initial))
        if header.protocolNumber == IPProtocol.udp, value == 0 { value = 0xFFFF }
        frame.store(value, at: position)
    }

    static func isValid(_ frame: UnsafeRawBufferPointer, _ header: IPHeader) -> Bool {
        if case .v4 = header.source, fold(sum(frame, from: header.offset, to: header.offset + header.headerLength)) != 0
        {
            return false
        }
        let end = header.offset + header.totalLength
        switch header.transport {
        case .tcp, .udp, .icmp:
            let initial =
                header.protocolNumber == IPProtocol.icmp
                ? 0
                : pseudoHeader(
                    source: header.source, destination: header.destination, protocolNumber: header.protocolNumber,
                    length: end - header.transportOffset)
            return fold(sum(frame, from: header.transportOffset, to: end, initial: initial)) == 0
        case .other:
            return true
        }
    }
}

extension UnsafeMutableRawBufferPointer {
    @inline(__always)
    func store(_ value: UInt16, at offset: Int) {
        self[offset] = UInt8(value >> 8)
        self[offset + 1] = UInt8(value & 0xFF)
    }

    @inline(__always)
    func store(_ value: UInt32, at offset: Int) {
        for index in 0..<4 { self[offset + index] = UInt8(truncatingIfNeeded: value >> UInt32(24 - 8 * index)) }
    }

    func store(_ address: HostAddress, at offset: Int) {
        switch address {
        case .v4(let value): store(value, at: offset)
        case .v6(let bits):
            for (index, byte) in bits.bytes.enumerated() { self[offset + index] = byte }
        }
    }
}

// Frames the filter sends the guest in place of what it refused, or as an answer it gives itself: a RST, an ICMP
// destination unreachable, or a DNS answer over UDP from the server the guest asked.
enum ReplyFrames {
    // From the remote side of a refused TCP segment. To a SYN, <SEQ=0><ACK=SEG.SEQ+SEG.LEN><CTL=RST,ACK> (RFC 9293
    // 3.10.7.1); later, at the sequence number the receiver expects (RFC 5961 3).
    static func reset(answering parsed: ParsedFrame, sequence: UInt32? = nil)
        -> [UInt8]?
    {
        guard let ip = parsed.ip, let tcp = parsed.tcp, !tcp.flags.contains(.rst) else { return nil }
        var length = UInt32(ip.payloadLength)
        if tcp.flags.contains(.syn) { length &+= 1 }
        if tcp.flags.contains(.fin) { length &+= 1 }
        let segment = TCPSegment(
            sourcePort: tcp.destinationPort, destinationPort: tcp.sourcePort,
            sequence: sequence ?? (tcp.flags.contains(.ack) ? tcp.acknowledgment : 0),
            acknowledgment: tcp.sequence &+ length, flags: [.rst, .ack])
        return tcpFrame(
            source: parsed.destination, destination: parsed.source, from: ip.destination, to: ip.source, segment)
    }

    struct TCPSegment {
        var sourcePort: UInt16
        var destinationPort: UInt16
        var sequence: UInt32
        var acknowledgment: UInt32
        var flags: TCPFlags
    }

    static func tcpFrame(
        source: MAC, destination: MAC, from sourceAddress: HostAddress, to destinationAddress: HostAddress,
        _ segment: TCPSegment
    ) -> [UInt8] {
        let tcpLength = 20
        var frame = ethernet(source: source, destination: destination, ipv6: sourceAddress.isIPv6)
        frame += ipHeader(
            from: sourceAddress, to: destinationAddress, protocolNumber: IPProtocol.tcp, length: tcpLength)
        let tcpOffset = frame.count
        frame += [UInt8](repeating: 0, count: tcpLength)
        frame.withUnsafeMutableBytes { bytes in
            bytes.store(segment.sourcePort, at: tcpOffset)
            bytes.store(segment.destinationPort, at: tcpOffset + 2)
            bytes.store(segment.sequence, at: tcpOffset + 4)
            bytes.store(segment.acknowledgment, at: tcpOffset + 8)
            bytes[tcpOffset + 12] = 5 << 4
            bytes[tcpOffset + 13] = segment.flags.rawValue
            finish(bytes)
        }
        return frame
    }

    // Destination unreachable: administratively prohibited, ICMP type 3 code 13 (RFC 1812 5.2.7.1) and ICMPv6 type 1
    // code 1 (RFC 4443 3.1), or port unreachable, code 3 (RFC 1122 4.1.3.1) and code 4.
    enum Unreachable {
        case prohibited
        case port

        func code(ipv6: Bool) -> UInt8 {
            switch self {
            case .prohibited: ipv6 ? 1 : 13
            case .port: ipv6 ? 4 : 3
            }
        }
    }

    // Quoting the offending packet, never for an ICMP error, a multicast or broadcast, a later fragment or a source
    // that is not one host (RFC 1122 3.2.2, RFC 4443 2.4(e)).
    static func unreachable(_ kind: Unreachable, answering frame: UnsafeRawBufferPointer, _ parsed: ParsedFrame)
        -> [UInt8]?
    {
        guard let ip = parsed.ip, !ip.isLaterFragment, !parsed.destination.isGroup, !isError(ip),
            isOneHost(ip.source), isOneHost(ip.destination)
        else { return nil }
        let isIPv6 = ip.source.isIPv6
        let quoteEnd = min(ip.offset + ip.totalLength, isIPv6 ? ip.offset + 1280 - 48 : ip.offset + ip.headerLength + 8)
        let quote = Array(frame[ip.offset..<quoteEnd])
        var message: [UInt8] = [isIPv6 ? 1 : 3, kind.code(ipv6: isIPv6), 0, 0, 0, 0, 0, 0]
        message += quote
        var reply = ethernet(source: parsed.destination, destination: parsed.source, ipv6: isIPv6)
        reply += ipHeader(
            from: ip.destination, to: ip.source, protocolNumber: isIPv6 ? IPProtocol.icmpv6 : IPProtocol.icmp,
            length: message.count)
        reply += message
        reply.withUnsafeMutableBytes { finish($0) }
        return reply
    }

    // A UDP datagram from `server`, as the answer of the guest's query to it.
    static func udp(
        source: MAC, destination: MAC, from server: HostAddress, port serverPort: UInt16, to guest: HostAddress,
        port guestPort: UInt16, payload: [UInt8]
    ) -> [UInt8] {
        var frame = ethernet(source: source, destination: destination, ipv6: server.isIPv6)
        frame += ipHeader(from: server, to: guest, protocolNumber: IPProtocol.udp, length: 8 + payload.count)
        let udpOffset = frame.count
        frame += [0, 0, 0, 0, 0, 0, 0, 0] + payload
        frame.withUnsafeMutableBytes { bytes in
            bytes.store(serverPort, at: udpOffset)
            bytes.store(guestPort, at: udpOffset + 2)
            bytes.store(UInt16(8 + payload.count), at: udpOffset + 4)
            finish(bytes)
        }
        return frame
    }

    static func isError(_ ip: IPHeader) -> Bool {
        guard case .icmp(let icmp) = ip.transport else { return false }
        return ip.source.isIPv6 ? icmp.type < 128 : [3, 4, 5, 11, 12].contains(icmp.type)
    }

    static func isOneHost(_ address: HostAddress) -> Bool {
        switch address {
        case .v4(let value): value != 0 && value != .max && value >> 28 != 0xE
        case .v6(let bits): !bits.isUnspecified && !bits.isMulticast
        }
    }

    private static func ethernet(source: MAC, destination: MAC, ipv6: Bool) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 14)
        for index in 0..<6 {
            bytes[index] = UInt8(truncatingIfNeeded: destination.value >> UInt64(40 - 8 * index))
            bytes[6 + index] = UInt8(truncatingIfNeeded: source.value >> UInt64(40 - 8 * index))
        }
        bytes[12] = ipv6 ? 0x86 : 0x08
        bytes[13] = ipv6 ? 0xDD : 0x00
        return bytes
    }

    private static func ipHeader(
        from source: HostAddress, to destination: HostAddress, protocolNumber: UInt8, length: Int
    )
        -> [UInt8]
    {
        if source.isIPv6 {
            var header = [UInt8](repeating: 0, count: 40)
            header[0] = 0x60
            header[4] = UInt8(truncatingIfNeeded: length >> 8)
            header[5] = UInt8(truncatingIfNeeded: length)
            header[6] = protocolNumber
            header[7] = 64
            header.withUnsafeMutableBytes { bytes in
                bytes.store(source, at: 8)
                bytes.store(destination, at: 24)
            }
            return header
        }
        var header = [UInt8](repeating: 0, count: 20)
        header[0] = 0x45
        let total = 20 + length
        header[2] = UInt8(truncatingIfNeeded: total >> 8)
        header[3] = UInt8(truncatingIfNeeded: total)
        header[6] = 0x40
        header[8] = 64
        header[9] = protocolNumber
        header.withUnsafeMutableBytes { bytes in
            bytes.store(source, at: 12)
            bytes.store(destination, at: 16)
        }
        return header
    }

    private static func finish(_ bytes: UnsafeMutableRawBufferPointer) {
        guard let parsed = FrameParser.parse(UnsafeRawBufferPointer(bytes)), let ip = parsed.ip else { return }
        Checksum.complete(bytes, ip)
    }
}
