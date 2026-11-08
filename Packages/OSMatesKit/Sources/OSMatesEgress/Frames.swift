import Foundation

// Reads of a frame's bytes, each checked against its length: a guest's frame is untrusted (ADR-0086, ADR-0103).
extension UnsafeRawBufferPointer {
    @inline(__always)
    func u8(_ offset: Int) -> UInt8? {
        offset >= 0 && offset < count ? self[offset] : nil
    }

    @inline(__always)
    func u16(_ offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= count else { return nil }
        return UInt16(self[offset]) << 8 | UInt16(self[offset + 1])
    }

    @inline(__always)
    func u32(_ offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        return UInt32(self[offset]) << 24 | UInt32(self[offset + 1]) << 16 | UInt32(self[offset + 2]) << 8
            | UInt32(self[offset + 3])
    }

    @inline(__always)
    func mac(_ offset: Int) -> MAC? {
        guard offset >= 0, offset + 6 <= count else { return nil }
        var value: UInt64 = 0
        for index in offset..<offset + 6 { value = value << 8 | UInt64(self[index]) }
        return MAC(value: value)
    }

    @inline(__always)
    func ipv6(_ offset: Int) -> IPv6Bits? {
        guard offset >= 0, offset + 16 <= count else { return nil }
        var high: UInt64 = 0
        var low: UInt64 = 0
        for index in 0..<8 { high = high << 8 | UInt64(self[offset + index]) }
        for index in 8..<16 { low = low << 8 | UInt64(self[offset + index]) }
        return IPv6Bits(high: high, low: low)
    }
}

enum EtherType {
    static let ipv4: UInt16 = 0x0800
    static let arp: UInt16 = 0x0806
    static let vlan: UInt16 = 0x8100
    static let qinq: UInt16 = 0x88A8
    static let ipv6: UInt16 = 0x86DD
}

enum IPProtocol {
    static let icmp: UInt8 = 1
    static let tcp: UInt8 = 6
    static let udp: UInt8 = 17
    static let icmpv6: UInt8 = 58
    static let hopByHop: UInt8 = 0
    static let routing: UInt8 = 43
    static let fragment: UInt8 = 44
    static let destinationOptions: UInt8 = 60
    static let noNext: UInt8 = 59
}

struct TCPFlags: OptionSet, Hashable, Sendable {
    let rawValue: UInt8
    static let fin = TCPFlags(rawValue: 0x01)
    static let syn = TCPFlags(rawValue: 0x02)
    static let rst = TCPFlags(rawValue: 0x04)
    static let psh = TCPFlags(rawValue: 0x08)
    static let ack = TCPFlags(rawValue: 0x10)
}

struct ARPHeader: Hashable, Sendable {
    var operation: UInt16
    var senderMAC: MAC
    var senderAddress: UInt32
    var targetMAC: MAC
    var targetAddress: UInt32
}

struct TCPHeader: Hashable, Sendable {
    var sourcePort: UInt16
    var destinationPort: UInt16
    var sequence: UInt32
    var acknowledgment: UInt32
    var flags: TCPFlags
    var headerLength: Int
    // RFC 7413's option, kind 34.
    var hasFastOpen: Bool
}

struct UDPHeader: Hashable, Sendable {
    var sourcePort: UInt16
    var destinationPort: UInt16
}

struct ICMPHeader: Hashable, Sendable {
    var type: UInt8
    var code: UInt8
    // An echo's identifier, which keys its flow.
    var identifier: UInt16
}

// Where an IPv6 neighbor message points and the link-layer address its option carries (RFC 4861 4.3, 4.4).
struct NeighborMessage: Hashable, Sendable {
    var target: IPv6Bits?
    var linkLayer: MAC?
}

enum Transport: Hashable, Sendable {
    case tcp(TCPHeader)
    case udp(UDPHeader)
    case icmp(ICMPHeader)
    case other(UInt8)
}

struct IPHeader: Hashable, Sendable {
    var source: HostAddress
    var destination: HostAddress
    var protocolNumber: UInt8
    var offset: Int
    var headerLength: Int
    // From the IP header's start through the payload the header says.
    var totalLength: Int
    // IPv4's TTL, IPv6's hop limit, which the link's own messages fix (RFC 4861 6.1, RFC 3810 5).
    var hopLimit: UInt8
    var hasOptions: Bool
    // IPv6 whose one extension header is a hop-by-hop header with only Router Alert and padding, as MLD sends.
    var hasOnlyRouterAlert: Bool = false
    var isFragment: Bool
    // A fragment after the first, which has no transport header.
    var isLaterFragment: Bool
    // The first of several fragments: its transport header is whole and its payload is not (RFC 8200 4.5).
    var isFirstFragment: Bool = false
    var transportOffset: Int
    var transport: Transport
    var payloadOffset: Int
    var payloadLength: Int
}

enum FrameContent: Hashable, Sendable {
    case arp(ARPHeader)
    case ip(IPHeader)
    case other(UInt16)
}

// A frame read without a copy: Ethernet, an 802.1Q tag, ARP, IPv4 (options and fragments flagged), IPv6 with its
// extension headers walked through a first fragment's header, and TCP, UDP, ICMP and ICMPv6.
struct ParsedFrame: Hashable, Sendable {
    var destination: MAC
    var source: MAC
    var etherType: UInt16
    var isTagged: Bool
    var networkOffset: Int
    var content: FrameContent

    var ip: IPHeader? {
        if case .ip(let header) = content { header } else { nil }
    }

    var tcp: TCPHeader? {
        if case .tcp(let header)? = ip?.transport { header } else { nil }
    }

    var udp: UDPHeader? {
        if case .udp(let header)? = ip?.transport { header } else { nil }
    }

    var icmp: ICMPHeader? {
        if case .icmp(let header)? = ip?.transport { header } else { nil }
    }

    var isICMPv6: Bool {
        guard let ip, case .icmp = ip.transport else { return false }
        return ip.source.isIPv6
    }
}

enum FrameParser {
    static let ethernetHeader = 14

    // Nil for a frame whose lengths do not add up; the filter drops it.
    static func parse(_ frame: UnsafeRawBufferPointer) -> ParsedFrame? {
        guard let destination = frame.mac(0), let source = frame.mac(6), var etherType = frame.u16(12) else {
            return nil
        }
        var offset = ethernetHeader
        var isTagged = false
        while etherType == EtherType.vlan || etherType == EtherType.qinq {
            guard let inner = frame.u16(offset + 2), !isTagged || etherType == EtherType.vlan else { return nil }
            isTagged = true
            etherType = inner
            offset += 4
        }
        let content: FrameContent
        switch etherType {
        case EtherType.arp:
            guard let arp = arp(frame, at: offset) else { return nil }
            content = .arp(arp)
        case EtherType.ipv4:
            guard let header = ipv4(frame, at: offset) else { return nil }
            content = .ip(header)
        case EtherType.ipv6:
            guard let header = ipv6(frame, at: offset) else { return nil }
            content = .ip(header)
        default:
            content = .other(etherType)
        }
        return ParsedFrame(
            destination: destination, source: source, etherType: etherType, isTagged: isTagged, networkOffset: offset,
            content: content)
    }

    // RFC 826 for IPv4 over Ethernet only.
    static func arp(_ frame: UnsafeRawBufferPointer, at offset: Int) -> ARPHeader? {
        guard frame.u16(offset) == 1, frame.u16(offset + 2) == EtherType.ipv4, frame.u8(offset + 4) == 6,
            frame.u8(offset + 5) == 4, let operation = frame.u16(offset + 6), let senderMAC = frame.mac(offset + 8),
            let senderAddress = frame.u32(offset + 14), let targetMAC = frame.mac(offset + 18),
            let targetAddress = frame.u32(offset + 24)
        else { return nil }
        return ARPHeader(
            operation: operation, senderMAC: senderMAC, senderAddress: senderAddress, targetMAC: targetMAC,
            targetAddress: targetAddress)
    }

    static func ipv4(_ frame: UnsafeRawBufferPointer, at offset: Int) -> IPHeader? {
        guard let first = frame.u8(offset), first >> 4 == 4 else { return nil }
        let headerLength = Int(first & 0x0F) * 4
        guard headerLength >= 20, let total = frame.u16(offset + 2), Int(total) >= headerLength,
            offset + Int(total) <= frame.count, let fragment = frame.u16(offset + 6),
            let hopLimit = frame.u8(offset + 8), let protocolNumber = frame.u8(offset + 9),
            let source = frame.u32(offset + 12),
            let destination = frame.u32(offset + 16)
        else { return nil }
        let moreFragments = fragment & 0x2000 != 0
        let fragmentOffset = fragment & 0x1FFF
        let isLater = fragmentOffset != 0
        let transportOffset = offset + headerLength
        let end = offset + Int(total)
        var transport = Transport.other(protocolNumber)
        var payloadOffset = transportOffset
        var payloadEnd = end
        if !isLater {
            guard
                let (parsed, payload, limit) = Self.transport(
                    frame, protocolNumber, at: transportOffset, end: end, wholeDatagram: !moreFragments)
            else { return nil }
            transport = parsed
            payloadOffset = payload
            payloadEnd = limit
        }
        return IPHeader(
            source: .v4(source), destination: .v4(destination), protocolNumber: protocolNumber, offset: offset,
            headerLength: headerLength, totalLength: Int(total), hopLimit: hopLimit, hasOptions: headerLength > 20,
            isFragment: moreFragments || isLater, isLaterFragment: isLater, isFirstFragment: moreFragments && !isLater,
            transportOffset: transportOffset, transport: transport, payloadOffset: payloadOffset,
            payloadLength: payloadEnd - payloadOffset)
    }

    // Extension headers in any order (RFC 8200 4.1); a first fragment's walk goes on, a later one's ends.
    static func ipv6(_ frame: UnsafeRawBufferPointer, at offset: Int) -> IPHeader? {
        guard let first = frame.u8(offset), first >> 4 == 6, let payloadLength = frame.u16(offset + 4),
            var next = frame.u8(offset + 6), let hopLimit = frame.u8(offset + 7), let source = frame.ipv6(offset + 8),
            let destination = frame.ipv6(offset + 24)
        else { return nil }
        let end = offset + 40 + Int(payloadLength)
        guard end <= frame.count else { return nil }
        var cursor = offset + 40
        var hasOptions = false
        var isFragment = false
        var isLater = false
        var moreFragments = false
        var headers = 0
        var routerAlertOnly = false
        walk: while true {
            switch next {
            case IPProtocol.hopByHop, IPProtocol.routing, IPProtocol.destinationOptions:
                guard let following = frame.u8(cursor), let length = frame.u8(cursor + 1) else { return nil }
                let size = (Int(length) + 1) * 8
                guard cursor + size <= end else { return nil }
                routerAlertOnly =
                    headers == 0 && next == IPProtocol.hopByHop
                    && Self.holdsOnlyRouterAlert(frame, from: cursor + 2, to: cursor + size)
                hasOptions = true
                next = following
                cursor += size
            case IPProtocol.fragment:
                guard let following = frame.u8(cursor), let field = frame.u16(cursor + 2), cursor + 8 <= end else {
                    return nil
                }
                guard !isFragment else { return nil }
                isFragment = true
                isLater = field >> 3 != 0
                moreFragments = field & 1 != 0
                next = following
                cursor += 8
                if isLater { break walk }
            default:
                break walk
            }
            headers += 1
            guard headers <= 8 else { return nil }
        }
        var transport = Transport.other(next)
        var payloadOffset = cursor
        var payloadEnd = end
        if !isLater {
            guard
                let (parsed, payload, limit) = Self.transport(
                    frame, next, at: cursor, end: end, wholeDatagram: !moreFragments)
            else { return nil }
            transport = parsed
            payloadOffset = payload
            payloadEnd = limit
        }
        return IPHeader(
            source: .v6(source), destination: .v6(destination), protocolNumber: next, offset: offset,
            headerLength: cursor - offset, totalLength: end - offset, hopLimit: hopLimit, hasOptions: hasOptions,
            hasOnlyRouterAlert: routerAlertOnly && headers == 1 && !isFragment, isFragment: isFragment,
            isLaterFragment: isLater, isFirstFragment: moreFragments && !isLater, transportOffset: cursor,
            transport: transport, payloadOffset: payloadOffset, payloadLength: payloadEnd - payloadOffset)
    }

    // Options of a hop-by-hop header: one Router Alert (type 5, RFC 2711) and Pad1 or PadN around it (RFC 8200 4.2).
    static func holdsOnlyRouterAlert(_ frame: UnsafeRawBufferPointer, from start: Int, to end: Int) -> Bool {
        var cursor = start
        var alerts = 0
        while cursor < end, let type = frame.u8(cursor) {
            if type == 0 {
                cursor += 1
                continue
            }
            guard let length = frame.u8(cursor + 1), cursor + 2 + Int(length) <= end else { return false }
            switch type {
            case 1: break
            case 5 where length == 2: alerts += 1
            default: return false
            }
            cursor += 2 + Int(length)
        }
        return alerts == 1
    }

    // A UDP length is the whole datagram's (RFC 768), so a first fragment's may pass the fragment's end.
    static func transport(
        _ frame: UnsafeRawBufferPointer, _ protocolNumber: UInt8, at offset: Int, end: Int, wholeDatagram: Bool = true
    ) -> (Transport, Int, Int)? {
        switch protocolNumber {
        case IPProtocol.tcp:
            guard offset + 20 <= end, let source = frame.u16(offset), let destination = frame.u16(offset + 2),
                let sequence = frame.u32(offset + 4), let acknowledgment = frame.u32(offset + 8),
                let dataOffset = frame.u8(offset + 12), let flags = frame.u8(offset + 13)
            else { return nil }
            let headerLength = Int(dataOffset >> 4) * 4
            guard headerLength >= 20, offset + headerLength <= end else { return nil }
            let header = TCPHeader(
                sourcePort: source, destinationPort: destination, sequence: sequence, acknowledgment: acknowledgment,
                flags: TCPFlags(rawValue: flags & 0x3F), headerLength: headerLength,
                hasFastOpen: fastOpen(frame, from: offset + 20, to: offset + headerLength))
            return (.tcp(header), offset + headerLength, end)
        case IPProtocol.udp:
            guard offset + 8 <= end, let source = frame.u16(offset), let destination = frame.u16(offset + 2),
                let length = frame.u16(offset + 4), Int(length) >= 8, !wholeDatagram || offset + Int(length) <= end
            else { return nil }
            return (
                .udp(UDPHeader(sourcePort: source, destinationPort: destination)), offset + 8,
                min(end, offset + Int(length))
            )
        case IPProtocol.icmp, IPProtocol.icmpv6:
            guard offset + 8 <= end, let type = frame.u8(offset), let code = frame.u8(offset + 1),
                let identifier = frame.u16(offset + 4)
            else { return nil }
            return (.icmp(ICMPHeader(type: type, code: code, identifier: identifier)), offset + 8, end)
        default:
            return (.other(protocolNumber), offset, end)
        }
    }

    // Whether the TCP options hold Fast Open's cookie option (kind 34).
    static func fastOpen(_ frame: UnsafeRawBufferPointer, from start: Int, to end: Int) -> Bool {
        var cursor = start
        while cursor < end, let kind = frame.u8(cursor) {
            switch kind {
            case 0: return false
            case 1: cursor += 1
            default:
                guard let length = frame.u8(cursor + 1), length >= 2 else { return false }
                if kind == 34 { return true }
                cursor += Int(length)
            }
        }
        return false
    }

    // An NS's or NA's target and the source or target link-layer option it carries (RFC 4861 4.3, 4.4).
    static func neighbor(_ frame: UnsafeRawBufferPointer, _ header: IPHeader) -> NeighborMessage {
        guard case .icmp(let icmp) = header.transport, icmp.type == 135 || icmp.type == 136 else {
            return NeighborMessage()
        }
        let start = header.transportOffset
        let end = header.offset + header.totalLength
        let target = start + 24 <= end ? frame.ipv6(start + 8) : nil
        var cursor = start + 24
        var linkLayer: MAC?
        while cursor + 2 <= end, let type = frame.u8(cursor), let length = frame.u8(cursor + 1), length > 0 {
            let size = Int(length) * 8
            guard cursor + size <= end else { break }
            if (type == 1 && icmp.type == 135) || (type == 2 && icmp.type == 136) {
                linkLayer = frame.mac(cursor + 2)
            }
            cursor += size
        }
        return NeighborMessage(target: target, linkLayer: linkLayer)
    }

    // Destination unreachable, time exceeded and parameter problem, and source quench and packet too big.
    static func isError(_ header: IPHeader) -> Bool {
        guard case .icmp(let icmp) = header.transport else { return false }
        return header.isICMPv6 ? (1...4).contains(icmp.type) : [3, 4, 11, 12].contains(icmp.type)
    }

    // The quoted packet's addresses, nil unless both lie inside the error.
    static func quotedAddresses(_ frame: UnsafeRawBufferPointer, _ header: IPHeader)
        -> (source: HostAddress, destination: HostAddress)?
    {
        guard isError(header) else { return nil }
        let start = header.payloadOffset
        let end = header.offset + header.totalLength
        if header.isICMPv6 {
            guard start + 40 <= end, let source = frame.ipv6(start + 8), let destination = frame.ipv6(start + 24) else {
                return nil
            }
            return (.v6(source), .v6(destination))
        }
        guard start + 20 <= end, let source = frame.u32(start + 12), let destination = frame.u32(start + 16) else {
            return nil
        }
        return (.v4(source), .v4(destination))
    }

    // The flow an ICMP or ICMPv6 error from the network is about, from the header it quotes (RFC 792, RFC 4443 3): the
    // guest's packet, so its source is the guest's end; a link-local remote is the Mac's when the error came from the
    // Mac's MAC, since only the node holding such an address reports on it (RFC 4291 2.5.6). IPv6 quoted with
    // extension headers is not read.
    static func quotedFlow(_ frame: UnsafeRawBufferPointer, _ header: IPHeader, linkPeer: MAC, macMAC: MAC?)
        -> FlowKey?
    {
        guard isError(header) else { return nil }
        let ipv6 = header.isICMPv6
        let start = header.payloadOffset
        let end = header.offset + header.totalLength
        guard let first = frame.u8(start) else { return nil }
        let source: HostAddress
        let destination: HostAddress
        let protocolNumber: UInt8
        let transport: Int
        if ipv6 {
            guard first >> 4 == 6, let next = frame.u8(start + 6), let from = frame.ipv6(start + 8),
                let to = frame.ipv6(start + 24)
            else { return nil }
            (source, destination, protocolNumber, transport) = (.v6(from), .v6(to), next, start + 40)
        } else {
            let length = Int(first & 0x0F) * 4
            guard first >> 4 == 4, length >= 20, let number = frame.u8(start + 9), let from = frame.u32(start + 12),
                let to = frame.u32(start + 16)
            else { return nil }
            (source, destination, protocolNumber, transport) = (.v4(from), .v4(to), number, start + length)
        }
        guard transport + 8 <= end else { return nil }
        let remoteIsMac = FlowKey.remoteIsMac(destination, linkPeer: linkPeer, macMAC: macMAC)
        switch protocolNumber {
        case IPProtocol.tcp, IPProtocol.udp:
            guard let sourcePort = frame.u16(transport), let destinationPort = frame.u16(transport + 2) else {
                return nil
            }
            return FlowKey(
                protocolNumber: protocolNumber, guest: source, guestPort: sourcePort, remote: destination,
                remotePort: destinationPort, remoteIsMac: remoteIsMac)
        case IPProtocol.icmp, IPProtocol.icmpv6:
            guard frame.u8(transport) == (ipv6 ? 128 : 8), let identifier = frame.u16(transport + 4) else { return nil }
            return FlowKey(
                protocolNumber: protocolNumber, guest: source, guestPort: identifier, remote: destination,
                remotePort: identifier, remoteIsMac: remoteIsMac)
        default:
            return nil
        }
    }

    // A router advertisement's prefixes with the on-link flag (RFC 4861 4.6.2).
    static func advertisedPrefixes(_ frame: UnsafeRawBufferPointer, _ header: IPHeader) -> [AddressRange] {
        guard case .icmp(let icmp) = header.transport, icmp.type == 134 else { return [] }
        let end = header.offset + header.totalLength
        var cursor = header.transportOffset + 16
        var prefixes: [AddressRange] = []
        while cursor + 2 <= end, let type = frame.u8(cursor), let length = frame.u8(cursor + 1), length > 0 {
            let size = Int(length) * 8
            guard cursor + size <= end else { break }
            if type == 3, size == 32, let prefixLength = frame.u8(cursor + 2), prefixLength <= 128,
                let flags = frame.u8(cursor + 3), flags & 0x80 != 0, let prefix = frame.ipv6(cursor + 16)
            {
                prefixes.append(AddressRange(address: .v6(prefix), prefixLength: Int(prefixLength)))
            }
            cursor += size
        }
        return prefixes
    }
}

// A DHCP message's op, the client's Ethernet address, its type (option 53) and the address it gives (RFC 2131 2,
// RFC 2132).
struct DHCPMessage: Hashable, Sendable {
    static let ack: UInt8 = 5

    var operation: UInt8
    var transactionID: UInt32
    var type: UInt8?
    var yourAddress: UInt32
    var clientAddress: UInt32
    var relayAddress: UInt32
    var hops: UInt8
    var hasRelayAgentInformation: Bool
    var serverIdentifier: UInt32?
    // chaddr, when htype is Ethernet and hlen 6.
    var client: MAC?

    static func parse(_ frame: UnsafeRawBufferPointer, _ header: IPHeader) -> DHCPMessage? {
        let start = header.payloadOffset
        let end = start + header.payloadLength
        guard start + 240 <= end, let operation = frame.u8(start), let yourAddress = frame.u32(start + 16),
            frame.u32(start + 236) == 0x6382_5363, let clientAddress = frame.u32(start + 12),
            let transactionID = frame.u32(start + 4), let relayAddress = frame.u32(start + 24),
            let hops = frame.u8(start + 3)
        else { return nil }
        let client = frame.u8(start + 1) == 1 && frame.u8(start + 2) == 6 ? frame.mac(start + 28) : nil
        var cursor = start + 240
        var type: UInt8?
        var serverIdentifier: UInt32?
        var hasRelayAgentInformation = false
        while cursor < end, let code = frame.u8(cursor), code != 255 {
            if code == 0 {
                cursor += 1
                continue
            }
            guard let length = frame.u8(cursor + 1), cursor + 2 + Int(length) <= end else { return nil }
            if code == 53 {
                guard length == 1, type == nil else { return nil }
                type = frame.u8(cursor + 2)
            }
            if code == 54 {
                guard length == 4, serverIdentifier == nil else { return nil }
                serverIdentifier = frame.u32(cursor + 2)
            }
            if code == 82 { hasRelayAgentInformation = true }
            cursor += 2 + Int(length)
        }
        return DHCPMessage(
            operation: operation, transactionID: transactionID, type: type, yourAddress: yourAddress,
            clientAddress: clientAddress, relayAddress: relayAddress, hops: hops,
            hasRelayAgentInformation: hasRelayAgentInformation,
            serverIdentifier: serverIdentifier, client: client)
    }
}
