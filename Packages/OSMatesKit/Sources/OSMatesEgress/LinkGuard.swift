import Foundation
import OSMatesDomain

// The guest's IPv4 identity comes from an ACK matching its pending DHCP request.
struct LinkGuard: Sendable {
    enum Verdict: Hashable, Sendable {
        case pass
        case drop(EgressReason)
    }

    let guestMAC: MAC
    // The Mac's address on the network, whose DHCP server and router it is.
    let gateway: UInt32?
    private(set) var macMAC: MAC?
    private(set) var lease: UInt32?
    private var pendingDHCP: UInt32?
    // The network's subnet, and its IPv6 prefixes from the Mac's router advertisements.
    var subnet: AddressRange?
    private(set) var prefixes: [AddressRange] = []
    // Peers on a shared network, by the MAC they answered ARP or neighbor discovery with through the filter.
    private(set) var peers: [HostAddress: MAC] = [:]
    // The IPv6 addresses the guest sent from or checked for duplicates, which its advertisements may name.
    private(set) var ownIPv6: Set<IPv6Bits> = []
    // Few, so a scan beats hashing on every frame (ADR-0153 point 18).
    var broadcasts: [UInt32] = []

    init(
        guestMAC: MAC, gateway: UInt32? = nil, macMAC: MAC? = nil, subnet: AddressRange? = nil,
        prefixes: [AddressRange] = []
    ) {
        self.guestMAC = guestMAC
        self.gateway = gateway
        self.macMAC = macMAC
        self.subnet = subnet
        self.prefixes = prefixes
    }

    mutating func inheritIdentity(from previous: LinkGuard) {
        macMAC = previous.macMAC
        lease = previous.lease
        pendingDHCP = previous.pendingDHCP
        prefixes = previous.prefixes
        ownIPv6 = previous.ownIPv6
    }

    // A new network: its subnet, the Mac's MAC and the guest's lease are learned again.
    mutating func reset(subnet: AddressRange?, prefixes: [AddressRange], macMAC: MAC?) {
        self.subnet = subnet
        self.prefixes = prefixes
        self.macMAC = macMAC
        lease = nil
        pendingDHCP = nil
        peers = [:]
        ownIPv6 = []
    }

    // Two halves, with the filter's every-mode stages between them (ADR-0153 point 3).
    mutating func checkOrigin(_ frame: UnsafeRawBufferPointer, _ parsed: ParsedFrame) -> Verdict {
        guard parsed.source == guestMAC else { return .drop(.link) }
        switch parsed.content {
        case .arp(let arp):
            guard arp.senderMAC == guestMAC else { return .drop(.link) }
            guard arp.senderAddress == 0 || arp.senderAddress == lease else { return .drop(.spoofed) }
        case .ip(let ip):
            if let verdict = checkSource(ip, frame) { return verdict }
            if isClientDHCP(frame, ip), parsed.destination != .broadcast, parsed.destination != macMAC {
                return .drop(.link)
            }
            learnOwn(frame, ip)
        case .other:
            break
        }
        return .pass
    }

    // Allowlist and blocked: no tags, unicast only to the Mac or a peer, group traffic only the link's own.
    func checkDestination(_ frame: UnsafeRawBufferPointer, _ parsed: ParsedFrame) -> Verdict {
        if parsed.isTagged { return .drop(.link) }
        switch parsed.content {
        case .arp(let arp):
            if !parsed.destination.isGroup, parsed.destination != macMAC,
                peers[.v4(arp.targetAddress)] != parsed.destination
            {
                return .drop(.link)
            }
            return .pass
        case .ip(let ip):
            if isClientDHCP(frame, ip) {
                let server = parsed.destination == macMAC
                return server || parsed.destination == .broadcast ? .pass : .drop(.link)
            }
            if isDHCPServerReply(ip) || isRouterMessage(ip) { return .drop(.link) }
            if ip.isICMPv6, case .icmp(let icmp) = ip.transport, icmp.type == 135 || icmp.type == 136 {
                let neighbor = FrameParser.neighbor(frame, ip)
                if let linkLayer = neighbor.linkLayer, linkLayer != guestMAC { return .drop(.link) }
                if icmp.type == 136, let target = neighbor.target, !ownIPv6.contains(target) { return .drop(.link) }
            }
            if parsed.destination.isGroup || isGroupAddress(ip.destination) {
                return isLinkTraffic(ip) ? .pass : .drop(.link)
            }
            if parsed.destination == macMAC { return .pass }
            if let peer = peers[ip.destination], peer == parsed.destination { return .pass }
            return .drop(.link)
        case .other:
            return .drop(.link)
        }
    }

    // 255.255.255.255, IPv4 and IPv6 multicast, and the bridge's broadcasts.
    func isGroupAddress(_ address: HostAddress) -> Bool {
        switch address {
        case .v4(let value): value == 0xFFFF_FFFF || value >> 28 == 0xE || broadcasts.contains(value)
        case .v6(let bits): bits.isMulticast
        }
    }

    // An inbound frame whose source is off the network comes only from the Mac's MAC.
    func fromNetwork(_ parsed: ParsedFrame) -> Verdict {
        guard let ip = parsed.ip else { return .pass }
        if !isOnLink(ip.source), let macMAC, parsed.source != macMAC { return .drop(.link) }
        return .pass
    }

    // Identity comes from DHCP; prefixes and peers come from validated neighbor messages.
    mutating func learn(_ frame: UnsafeRawBufferPointer, _ parsed: ParsedFrame, allowsPeer: (HostAddress) -> Bool) {
        switch parsed.content {
        case .arp(let arp) where arp.operation == 2 && arp.senderMAC == parsed.source:
            let address = HostAddress.v4(arp.senderAddress)
            if parsed.source != macMAC, allowsPeer(address) { peers[address] = parsed.source }
        case .ip(let ip):
            if case .udp(let udp) = ip.transport, udp.sourcePort == 67, udp.destinationPort == 68,
                isServer(ip.source), !ip.isFragment, !ip.hasOptions,
                let message = DHCPMessage.parse(frame, ip), message.operation == 2,
                message.client == guestMAC, message.transactionID == pendingDHCP,
                macMAC == nil || parsed.source == macMAC,
                message.serverIdentifier.map { ip.source == .v4($0) } ?? true,
                case .v4(let destination) = ip.destination,
                destination == 0xFFFF_FFFF || destination == message.yourAddress || destination == lease,
                parsed.destination == guestMAC || parsed.destination == .broadcast
            {
                if message.type == 6 { pendingDHCP = nil }
                if message.type == DHCPMessage.ack, message.yourAddress != 0,
                    subnet?.contains(.v4(message.yourAddress)) ?? true,
                    message.yourAddress != gateway, message.yourAddress != 0xFFFF_FFFF,
                    !broadcasts.contains(message.yourAddress)
                {
                    if macMAC == nil { macMAC = parsed.source }
                    lease = message.yourAddress
                    pendingDHCP = nil
                }
            }
            guard ip.isICMPv6, case .icmp(let icmp) = ip.transport else { return }
            if icmp.type == 134, parsed.source == macMAC {
                for prefix in FrameParser.advertisedPrefixes(frame, ip) where !prefixes.contains(prefix) {
                    prefixes.append(prefix)
                }
            }
            if icmp.type == 136, parsed.source != macMAC {
                let neighbor = FrameParser.neighbor(frame, ip)
                if let target = neighbor.target, neighbor.linkLayer == parsed.source, allowsPeer(.v6(target)) {
                    peers[.v6(target)] = parsed.source
                }
            }
        default:
            break
        }
    }

    // A source the guest may use, and the target of its duplicate address detection (RFC 4862 5.4).
    private mutating func learnOwn(_ frame: UnsafeRawBufferPointer, _ ip: IPHeader) {
        guard case .v6(let source) = ip.source else { return }
        if source.isUnspecified {
            if case .icmp(let icmp) = ip.transport, icmp.type == 135,
                let target = FrameParser.neighbor(frame, ip).target,
                isOwn(.v6(target)), ownIPv6.count < 64
            {
                ownIPv6.insert(target)
            }
        } else if ownIPv6.count < 64 {
            ownIPv6.insert(source)
        }
    }

    func isOwn(_ address: HostAddress) -> Bool {
        switch address {
        case .v4(let value): value == lease
        case .v6(let bits): bits.isLinkLocal || prefixes.contains { $0.contains(address) }
        }
    }

    func isOnLink(_ address: HostAddress) -> Bool {
        switch address {
        case .v4: subnet?.contains(address) ?? true
        case .v6(let bits): bits.isLinkLocal || bits.isMulticast || prefixes.contains { $0.contains(address) }
        }
    }

    // DHCP and the link's own ICMPv6 that stay on the link, which pass without a flow in every mode: a client's
    // message to the broadcast address or the server, the server's reply from its address and the Mac's MAC to the
    // broadcast address or the one it gives, neighbor and router discovery to on-link addresses with hop limit 255
    // (RFC 4861 6.1, 7.1), and MLD with hop limit 1 from a link-local source (RFC 3810 5).
    func staysOnLink(_ frame: UnsafeRawBufferPointer, _ parsed: ParsedFrame, _ ip: IPHeader, fromGuest: Bool) -> Bool {
        switch ip.transport {
        case .udp(let udp) where fromGuest && udp.sourcePort == 68 && udp.destinationPort == 67:
            return isClientDHCP(frame, ip)
        case .udp(let udp) where !fromGuest && udp.sourcePort == 67 && udp.destinationPort == 68:
            guard isServer(ip.source), macMAC == nil || parsed.source == macMAC,
                case .v4(let destination) = ip.destination,
                let message = DHCPMessage.parse(frame, ip), message.operation == 2
            else { return false }
            return destination == 0xFFFF_FFFF || destination == message.yourAddress || destination == lease
        case .icmp(let icmp) where ip.isICMPv6:
            guard case .v6(let destination) = ip.destination, case .v6(let source) = ip.source else { return false }
            switch icmp.type {
            case 133, 134, 135, 136, 137:
                let onLink = destination.isLinkLocal || destination.isMulticast || isOnLink(ip.destination)
                return ip.hopLimit == 255 && onLink && (source.isUnspecified || isOnLink(ip.source))
            default:
                return isListenerMessage(ip)
            }
        default:
            return false
        }
    }

    // An MLD query, report or done on the link (RFC 2710 3, RFC 3810 5), which carries a hop-by-hop Router Alert.
    func isListenerMessage(_ ip: IPHeader) -> Bool {
        guard ip.isICMPv6, case .icmp(let icmp) = ip.transport, [130, 131, 132, 143].contains(icmp.type),
            case .v6(let destination) = ip.destination, case .v6(let source) = ip.source
        else { return false }
        return ip.hopLimit == 1 && (source.isLinkLocal || source.isUnspecified)
            && (destination.isMulticast || destination.isLinkLocal)
    }

    // The DHCP server's address: the gateway's, or one on the subnet while the gateway is not known.
    private func isServer(_ address: HostAddress) -> Bool {
        guard case .v4(let value) = address else { return false }
        if let gateway { return value == gateway }
        return subnet?.contains(address) ?? true
    }

    mutating func sentDHCP(_ frame: UnsafeRawBufferPointer, _ parsed: ParsedFrame, _ ip: IPHeader) {
        guard checkDestination(frame, parsed) == .pass, isClientDHCP(frame, ip),
            let message = DHCPMessage.parse(frame, ip)
        else { return }
        pendingDHCP = message.type == 3 ? message.transactionID : nil
    }

    private func isClientDHCP(_ frame: UnsafeRawBufferPointer, _ ip: IPHeader) -> Bool {
        guard !ip.isFragment, !ip.hasOptions, case .v4(let source) = ip.source,
            case .udp(let udp) = ip.transport, udp.sourcePort == 68, udp.destinationPort == 67,
            ip.destination == .v4(0xFFFF_FFFF) || gateway.map { ip.destination == .v4($0) } == true,
            let message = DHCPMessage.parse(frame, ip), message.operation == 1,
            message.client == guestMAC, message.yourAddress == 0,
            message.relayAddress == 0, message.hops == 0, !message.hasRelayAgentInformation,
            [UInt8(1), 3, 4, 7, 8].contains(message.type ?? 0)
        else { return false }
        return source == message.clientAddress && (source == 0 || source == lease)
    }

    // IPv4 from the lease, or 0.0.0.0 for DHCP; IPv6 from a link-local address or the network's prefix, or :: for
    // duplicate address detection and MLD.
    private func checkSource(_ ip: IPHeader, _ frame: UnsafeRawBufferPointer) -> Verdict? {
        switch ip.source {
        case .v4(let value):
            if isClientDHCP(frame, ip) { return nil }
            if case .udp(let udp) = ip.transport, udp.sourcePort == 68, udp.destinationPort == 67,
                ip.destination == .v4(0xFFFF_FFFF) || gateway.map { ip.destination == .v4($0) } == true
            {
                return .drop(.spoofed)
            }
            return value == lease ? nil : .drop(.spoofed)
        case .v6(let bits):
            if bits.isUnspecified {
                guard ip.isICMPv6, case .icmp(let icmp) = ip.transport, [135, 143, 131, 132].contains(icmp.type) else {
                    return .drop(.spoofed)
                }
                return nil
            }
            return isOwn(ip.source) ? nil : .drop(.spoofed)
        }
    }

    // ARP, DHCP, neighbor and router solicitation and advertisement, and MLD: what broadcast and multicast carry.
    private func isLinkTraffic(_ ip: IPHeader) -> Bool {
        if case .udp(let udp) = ip.transport, udp.sourcePort == 68, udp.destinationPort == 67 { return true }
        guard ip.isICMPv6, case .icmp(let icmp) = ip.transport else { return false }
        return [130, 131, 132, 133, 135, 136, 143].contains(icmp.type)
    }

    private func isDHCPServerReply(_ ip: IPHeader) -> Bool {
        if case .udp(let udp) = ip.transport, udp.sourcePort == 67 { return true }
        return false
    }

    // A guest sends no router advertisement or redirect.
    private func isRouterMessage(_ ip: IPHeader) -> Bool {
        guard ip.isICMPv6, case .icmp(let icmp) = ip.transport else { return false }
        return icmp.type == 134 || icmp.type == 137
    }
}

extension IPHeader {
    var isICMPv6: Bool { protocolNumber == IPProtocol.icmpv6 && source.isIPv6 }
}
