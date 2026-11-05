import Foundation
import OSMatesDomain

// Its class keeps a decision toward a peer from serving the Mac at the same link-local address.
struct FlowKey: Hashable, Sendable {
    var protocolNumber: UInt8
    var guest: HostAddress
    var guestPort: UInt16
    var remote: HostAddress
    var remotePort: UInt16
    var remoteIsMac: Bool

    // An IPv6 link-local remote is the Mac only through its MAC (ADR-0153 point 6).
    static func remoteIsMac(_ remote: HostAddress, linkPeer: MAC, macMAC: MAC?) -> Bool {
        guard case .v6(let bits) = remote, bits.isLinkLocal, let macMAC else { return false }
        return linkPeer == macMAC
    }
}

struct Flow: Sendable {
    enum Decision: Hashable, Sendable {
        case allowed
        // Held at its first data on 443 until the hello's name decides.
        case held
        // Rewritten to a listener of the worker's, whose port it names.
        case diverted(listenerPort: UInt16)
        case refused(EgressReason)
    }

    var decision: Decision
    // The guest or the other end opened it.
    var fromGuest: Bool
    var rule: String?
    var name: DomainName?
    var nameSource: EgressRecord.NameSource?
    var created: UInt64
    var lastSeen: UInt64
    // TCP: the sequence numbers each side sends next, for a RST at the expected place (RFC 5961 3).
    var guestNext: UInt32 = 0
    var remoteNext: UInt32 = 0
    var guestFinished = false
    var remoteFinished = false
    var reset = false
    var established = false
    var bytesOut: UInt64 = 0
    var bytesIn: UInt64 = 0
    var hold: TLSHold?
    // The flow's allowed packets off the network got an answer since the last check.
    var answered = false
}

// At most 16,384 flows a machine, closed ones evicted first; TCP flows end an hour idle and 30 seconds after a FIN or
// RST, UDP after 60 seconds, DNS and ICMP after 30. Held flows count against 4 MiB and 1,024 holds a machine, kept as
// running totals.
struct FlowTable: Sendable {
    static let limit = 16_384
    static let holdLimit = 1_024
    static let holdBytes = 4 << 20

    struct Timeouts: Sendable {
        var tcpIdle: UInt64 = 3_600 * 1_000_000_000
        var tcpClosed: UInt64 = 30 * 1_000_000_000
        var udp: UInt64 = 60 * 1_000_000_000
        var short: UInt64 = 30 * 1_000_000_000
    }

    private(set) var flows: [FlowKey: Flow] = [:]
    let timeouts: Timeouts
    private(set) var holds: (count: Int, bytes: Int) = (0, 0)

    init(timeouts: Timeouts = Timeouts()) {
        self.timeouts = timeouts
        flows.reserveCapacity(Self.limit)
    }

    var count: Int { flows.count }

    subscript(key: FlowKey) -> Flow? {
        get { flows[key] }
        set { put(newValue, for: key) }
    }

    // False when the table is full of open flows.
    mutating func insert(_ flow: Flow, for key: FlowKey) -> Bool {
        if flows.count >= Self.limit, flows[key] == nil {
            guard let closed = flows.first(where: { $0.value.isClosed })?.key else { return false }
            put(nil, for: closed)
        }
        put(flow, for: key)
        return true
    }

    private mutating func put(_ flow: Flow?, for key: FlowKey) {
        let before = flows[key]?.heldBytes
        let after = flow?.heldBytes
        holds.count += (after == nil ? 0 : 1) - (before == nil ? 0 : 1)
        holds.bytes += (after ?? 0) - (before ?? 0)
        flows[key] = flow
    }

    func isExpired(_ flow: Flow, key: FlowKey, at now: UInt64) -> Bool {
        let idle = now &- flow.lastSeen
        switch key.protocolNumber {
        case IPProtocol.tcp: return idle > (flow.isClosed ? timeouts.tcpClosed : timeouts.tcpIdle)
        case IPProtocol.udp where key.remotePort == 53 || key.guestPort == 53: return idle > timeouts.short
        case IPProtocol.udp: return idle > timeouts.udp
        default: return idle > timeouts.short
        }
    }

    // The flows that ended, for their records; held ones past their wait are among them.
    mutating func expire(at now: UInt64, holdWait: UInt64) -> [(FlowKey, Flow)] {
        var ended: [(FlowKey, Flow)] = []
        for (key, flow) in flows {
            let holdPassed = flow.decision == .held && now &- (flow.hold?.since ?? flow.created) > holdWait
            if holdPassed || isExpired(flow, key: key, at: now) {
                ended.append((key, flow))
                put(nil, for: key)
            }
        }
        return ended
    }

    mutating func removeAll() -> [(FlowKey, Flow)] {
        defer {
            flows.removeAll(keepingCapacity: true)
            holds = (0, 0)
        }
        return flows.map { ($0.key, $0.value) }
    }
}

extension Flow {
    // What a held flow's hold takes, nil for any other flow.
    var heldBytes: Int? {
        guard decision == .held, let hold else { return nil }
        return hold.stored
    }

    var isClosed: Bool {
        reset || (guestFinished && remoteFinished)
            || {
                if case .refused = decision { true } else { false }
            }()
    }
}
