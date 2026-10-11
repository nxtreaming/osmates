import Foundation

// The headers of an Ethernet frame that the network device looks into (ADR-0042): at most one 802.1Q tag, IPv4 or
// IPv6, then TCP or UDP. Offsets count from the frame's first byte.
struct FrameHeaders {
    enum Transport: Equatable {
        case tcp(headerLength: Int)
        case udp
        // Another protocol, a header that does not fit, or IPv6 extension headers before the transport's.
        case other
    }

    static let ethernetHeaderLength = 14
    static let tagLength = 4

    // Where the IP header starts: after the Ethernet header and its tag, if it has one.
    var network: Int
    var isIPv6: Bool
    var ipHeaderLength: Int
    // The IP packet's length, as its header gives it.
    var ipLength: Int
    var isFragment: Bool
    var transport: Transport

    var transportOffset: Int { network + ipHeaderLength }

    // Nil for a frame that is not IP, or whose IP header does not fit.
    init?(_ frame: UnsafeRawBufferPointer) {
        guard let network = Self.network(of: frame) else { return nil }
        self.network = network
        let transportProtocol: UInt8
        switch frame.be16(network - 2) {
        case 0x0800:
            guard frame.count >= network + 20, frame[network] >> 4 == 4 else { return nil }
            isIPv6 = false
            ipHeaderLength = Int(frame[network] & 0x0F) * 4
            ipLength = Int(frame.be16(network + 2))
            guard ipHeaderLength >= 20, ipLength >= ipHeaderLength, frame.count >= network + ipHeaderLength else {
                return nil
            }
            // More fragments, or a fragment offset.
            isFragment = frame.be16(network + 6) & 0x3FFF != 0
            transportProtocol = frame[network + 9]
        case 0x86DD:
            guard frame.count >= network + 40, frame[network] >> 4 == 6 else { return nil }
            isIPv6 = true
            ipHeaderLength = 40
            ipLength = 40 + Int(frame.be16(network + 4))
            transportProtocol = frame[network + 6]
            isFragment = transportProtocol == 44
        default:
            return nil
        }
        let start = network + ipHeaderLength
        switch transportProtocol {
        case 6 where !isFragment && frame.count >= start + 20:
            let length = Int(frame[start + 12] >> 4) * 4
            transport = length >= 20 && frame.count >= start + length ? .tcp(headerLength: length) : .other
        case 17 where !isFragment && frame.count >= start + 8:
            transport = .udp
        default:
            transport = .other
        }
    }

    // Where a frame's payload starts, past its Ethernet header and an 802.1Q tag; nil when it is too short for one.
    static func network(of frame: UnsafeRawBufferPointer) -> Int? {
        guard frame.count >= ethernetHeaderLength else { return nil }
        guard frame.be16(12) == 0x8100 else { return ethernetHeaderLength }
        return frame.count >= ethernetHeaderLength + tagLength ? ethernetHeaderLength + tagLength : nil
    }

    // The sum of the TCP or UDP pseudo-header (RFC 9293, 3.1; RFC 8200, 8.1) for a transport length of `length`.
    func pseudoHeaderSum(of frame: UnsafeRawBufferPointer, protocol transportProtocol: UInt8, length: Int) -> UInt64 {
        let addresses = isIPv6 ? network + 8..<network + 40 : network + 12..<network + 20
        return InternetChecksum.add(UnsafeRawBufferPointer(rebasing: frame[addresses]))
            &+ UInt64(transportProtocol) &+ UInt64(length)
    }
}

// The Internet checksum (RFC 1071): the ones' complement of the ones' complement sum of 16-bit big-endian words.
enum InternetChecksum {
    // Adds `bytes` to `sum`, unfolded. Of several parts, all but the last have an even length.
    static func add(_ bytes: UnsafeRawBufferPointer, to sum: UInt64 = 0) -> UInt64 {
        // Summing 32-bit words gives the same ones' complement sum as 16-bit ones, as 2^16 is 1 modulo 2^16 - 1.
        var sum = sum
        var offset = 0
        while offset + 4 <= bytes.count {
            sum &+= UInt64(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            offset += 4
        }
        if offset + 2 <= bytes.count {
            sum &+= UInt64(bytes.be16(offset))
            offset += 2
        }
        if offset < bytes.count {
            sum &+= UInt64(bytes[offset]) << 8
        }
        return sum
    }

    static func fold(_ sum: UInt64) -> UInt16 {
        var sum = sum
        while sum >> 16 != 0 {
            sum = (sum & 0xFFFF) &+ (sum >> 16)
        }
        return UInt16(sum)
    }

    // The checksum field's value for `sum`. A sum of 0 goes as 0xFFFF, which UDP needs and TCP reads the same.
    static func field(_ sum: UInt64) -> UInt16 {
        let checksum = ~fold(sum)
        return checksum == 0 ? 0xFFFF : checksum
    }

    // Completes a partial checksum (VIRTIO 1.3, 5.1.6.2, point 2): the field at `start + offset`, which holds the
    // pseudo-header's sum, gets the checksum of the frame from `start` to its end.
    static func complete(_ frame: UnsafeMutableRawBufferPointer, start: Int, offset: Int) {
        let sum = add(UnsafeRawBufferPointer(rebasing: frame[start...]))
        frame.storeBE16(field(sum), at: start + offset)
    }
}

// A TCP frame cut into frames of `segmentSize` payload bytes at most, each with its own IP length, IPv4
// identification and header checksum, sequence number, flags (CWR on the first only, FIN and PSH on the last only)
// and TCP checksum, as a TCP segmentation offload does (VIRTIO 1.3, 5.1.6.2, point 3).
struct TCPSegments {
    let frame: UnsafeRawBufferPointer
    let headers: FrameHeaders
    let tcpHeaderLength: Int
    let segmentSize: Int

    // Nil unless the frame is TCP, not a fragment, and as long as its IP header says.
    init?(_ frame: UnsafeRawBufferPointer, headers: FrameHeaders, segmentSize: Int) {
        guard case .tcp(let tcpHeaderLength) = headers.transport, !headers.isFragment, segmentSize > 0,
            headers.ipLength == frame.count - headers.network
        else { return nil }
        self.frame = frame
        self.headers = headers
        self.tcpHeaderLength = tcpHeaderLength
        self.segmentSize = segmentSize
    }

    // The bytes every segment repeats: Ethernet, IP and TCP headers.
    var headerLength: Int { headers.transportOffset + tcpHeaderLength }
    var payloadLength: Int { frame.count - headerLength }
    var count: Int { max(1, (payloadLength + segmentSize - 1) / segmentSize) }
    // The largest segment, which `write` needs room for.
    var segmentLength: Int { headerLength + min(segmentSize, payloadLength) }

    // Writes segment `index` into `buffer`, which has room for `segmentLength` bytes; returns its length.
    func write(_ index: Int, into buffer: UnsafeMutableRawBufferPointer) -> Int {
        let start = headerLength + index * segmentSize
        let payload = min(segmentSize, frame.count - start)
        let length = headerLength + payload
        let target = UnsafeMutableRawBufferPointer(rebasing: buffer[0..<length])
        target.copyMemory(from: UnsafeRawBufferPointer(rebasing: frame[0..<headerLength]))
        UnsafeMutableRawBufferPointer(rebasing: target[headerLength...])
            .copyMemory(from: UnsafeRawBufferPointer(rebasing: frame[start..<start + payload]))

        let network = headers.network
        let tcp = headers.transportOffset
        if headers.isIPv6 {
            target.storeBE16(UInt16(tcpHeaderLength + payload), at: network + 4)
        } else {
            target.storeBE16(UInt16(headers.ipHeaderLength + tcpHeaderLength + payload), at: network + 2)
            target.storeBE16(frame.be16(network + 4) &+ UInt16(truncatingIfNeeded: index), at: network + 4)
            target.storeBE16(0, at: network + 10)
            let header = UnsafeRawBufferPointer(rebasing: target[network..<tcp])
            target.storeBE16(~InternetChecksum.fold(InternetChecksum.add(header)), at: network + 10)
        }
        target.storeBE32(frame.be32(tcp + 4) &+ UInt32(truncatingIfNeeded: index * segmentSize), at: tcp + 4)
        var flags = frame[tcp + 13]
        if index > 0 { flags &= ~0x80 }
        if index < count - 1 { flags &= ~0x09 }
        target[tcp + 13] = flags
        target.storeBE16(0, at: tcp + 16)
        let segment = UnsafeRawBufferPointer(rebasing: target[tcp...])
        let pseudoHeader = headers.pseudoHeaderSum(of: frame, protocol: 6, length: segment.count)
        target.storeBE16(InternetChecksum.field(InternetChecksum.add(segment, to: pseudoHeader)), at: tcp + 16)
        return length
    }
}

extension UnsafeRawBufferPointer {
    func be16(_ offset: Int) -> UInt16 {
        UInt16(bigEndian: loadUnaligned(fromByteOffset: offset, as: UInt16.self))
    }

    func be32(_ offset: Int) -> UInt32 {
        UInt32(bigEndian: loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }
}

extension UnsafeMutableRawBufferPointer {
    func storeBE16(_ value: UInt16, at offset: Int) {
        storeBytes(of: value.bigEndian, toByteOffset: offset, as: UInt16.self)
    }

    func storeBE32(_ value: UInt32, at offset: Int) {
        storeBytes(of: value.bigEndian, toByteOffset: offset, as: UInt32.self)
    }
}
