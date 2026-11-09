import Foundation
import OSMatesDomain

// DNS on a filtered run (ADR-0086 decision 12). A well-formed UDP query goes on to the network's DNS proxy at the
// gateway, its EDNS size lowered to 1232 (RFC 9715); in allowlist and blocked a query to any server is taken there
// and its reply's source written back (RFC 5625 3). What the policy refuses, and what belongs to the network, is
// answered here without asking anyone.
struct DNSForwarder: Sendable {
    static let maximumTTL: UInt32 = 300
    static let inFlightLimit = 64
    static let startsPerSecond = 200
    static let upstreamWait = UInt64(DNSLookupBudget.upstreamWait / .nanoseconds(1))

    struct PendingKey: Hashable, Sendable {
        var guest: HostAddress
        var guestPort: UInt16
        var id: UInt16
    }

    struct Pending: Sendable {
        var server: HostAddress
        var query: DNSMessage
        var rule: String?
        var sentAt: UInt64
        var guestMAC: MAC
        var serverMAC: MAC
        var answered = false
    }

    enum QueryAction: Sendable {
        // The guest's datagram goes on, to `server` when it was another, with this payload when it changed.
        case forward(to: HostAddress, payload: [UInt8]?)
        // An answer of the forwarder's own.
        case answer([UInt8])
        // Answered through the Mac's resolver, marked `reduced`.
        case resolve(DNSMessage)
        // Not the forwarder's: a query to another server in open.
        case pass
    }

    // An allowlist gives clients no ECH keys and no other addresses: HTTPS and SVCB (RFC 9460) are empty. So are a
    // credential host's in every mode, under its port's attribute leaf too, as ECH would hide its name from the relay
    // (ADR-0160 point 5).
    static func withholdsBinding(
        _ type: UInt16, of asked: AskedName, policy: CompiledPolicy, routed: [CredentialHost]
    ) -> Bool {
        guard type == DNSMessage.RecordType.https || type == DNSMessage.RecordType.svcb else { return false }
        if policy.mode == .allowlist { return true }
        guard case .name(let name) = asked else { return false }
        let host = name.labels.drop { $0.hasPrefix("_") }.joined(separator: ".")
        return routed.contains { $0.name == host }
    }

    // Nil for a message without one question, or whose name is no domain name.
    static func asked(in message: DNSMessage) -> AskedName? {
        guard message.questions.count == 1 else { return nil }
        if message.questions[0].name.isEmpty { return .root }
        return message.questionName.map(AskedName.name)
    }

    private(set) var pending: [PendingKey: Pending] = [:]
    // Lookups through the Mac's resolver under way, which count in flight beside the proxy's queries.
    private(set) var resolving = 0
    private var second: UInt64 = 0
    private var startsThisSecond = 0
    private(set) var upstreamSilent = false

    // A UDP query from the guest to `server`. `gateway` is the proxy's IPv4 address, if it has one; the proxy serves
    // no IPv6 (ADR-0086 decision 12). Without `resolves`, as on a host-only network, the Mac's resolver is not asked.
    // `routed` are the machine's credential hosts.
    mutating func query(
        _ payload: [UInt8], from guest: HostAddress, port: UInt16, to server: HostAddress, gateway: HostAddress?,
        policy: CompiledPolicy, macs: (guest: MAC, server: MAC), now: UInt64, records: inout [EgressRecord],
        machine: VirtualMachineID, resolves: Bool = true, routed: [CredentialHost] = []
    ) -> QueryAction {
        let isGateway = gateway == server
        guard isGateway || policy.mode != .open else { return .pass }
        guard let message = try? DNSMessage.parse(payload), !message.isResponse else {
            return .answer(
                DNSMessage.failure(id: DNSMessage.id(of: payload) ?? 0, code: DNSMessage.ResponseCode.formatError))
        }
        guard message.opcode == 0, message.questions.count == 1, let asked = Self.asked(in: message) else {
            let code =
                message.opcode == 0 ? DNSMessage.ResponseCode.formatError : DNSMessage.ResponseCode.notImplemented
            return .answer(DNSMessage.answer(to: message, code: code).encoded(limit: Self.size(offeredBy: message)))
        }
        let question = message.questions[0]
        if case .name(let name) = asked, let local = Self.local(message, name: name, policy: policy) {
            records.append(
                .dns(
                    name.text, type: Self.typeName(question.type), decision: local.decision, reason: local.reason,
                    rule: nil, machine: machine))
            return .answer(local.answer.encoded(limit: Self.size(offeredBy: message)))
        }
        let rule: String
        switch asked.answer(under: policy) {
        case .allowed(let allowed): rule = allowed
        case .noData:
            records.append(
                .dns(
                    asked.text, type: Self.typeName(question.type), decision: .refused, reason: .noRule,
                    machine: machine))
            return .answer(
                DNSMessage.answer(to: message, code: DNSMessage.ResponseCode.noError)
                    .encoded(limit: Self.size(offeredBy: message)))
        case .refused:
            records.append(
                .dns(
                    asked.text, type: Self.typeName(question.type), decision: .refused,
                    reason: policy.mode == .blocked ? .blockedMode : .noRule, machine: machine))
            return .answer(
                DNSMessage.answer(
                    to: message, code: DNSMessage.ResponseCode.nameError,
                    extendedError: DNSMessage.ExtendedError.blocked
                ).encoded(limit: Self.size(offeredBy: message)))
        }
        if Self.withholdsBinding(question.type, of: asked, policy: policy, routed: routed) {
            return .answer(
                DNSMessage.answer(to: message, code: DNSMessage.ResponseCode.noError)
                    .encoded(limit: Self.size(offeredBy: message)))
        }
        guard limitAllows(at: now) else {
            records.append(
                .dns(
                    asked.text, type: Self.typeName(question.type), decision: .refused, reason: .limit,
                    machine: machine))
            return .answer(
                DNSMessage.answer(to: message, code: DNSMessage.ResponseCode.serverFailure)
                    .encoded(limit: Self.size(offeredBy: message)))
        }
        guard let gateway, !gateway.isIPv6 else {
            guard resolves else {
                return .answer(
                    DNSMessage.answer(to: message, code: DNSMessage.ResponseCode.serverFailure)
                        .encoded(limit: Self.size(offeredBy: message)))
            }
            resolving += 1
            return .resolve(message)
        }
        var clamped: [UInt8]?
        if let edns = message.edns, edns.payloadSize > UInt16(DNSMessage.maximumUDP) {
            var copy = message
            copy.edns?.payloadSize = UInt16(DNSMessage.maximumUDP)
            clamped = copy.encoded()
        }
        pending[PendingKey(guest: guest, guestPort: port, id: message.id)] = Pending(
            server: server, query: message, rule: rule, sentAt: now, guestMAC: macs.guest, serverMAC: macs.server)
        return .forward(to: gateway, payload: clamped)
    }

    enum ReplyAction: Sendable {
        case pass
        // The reply as the guest gets it, from the server it asked.
        case replace(payload: [UInt8], from: HostAddress)
        case drop
    }

    // A reply from the proxy to a query the forwarder sent on. In allowlist its A and AAAA answers are bound to the
    // question and its CNAME chain, TTLs capped at 300 s, loopback stripped, the Mac's addresses kept only under a
    // `host` rule and others not globally reachable only under a range; the names it answered count for their addresses
    // (ADR-0086 decision 9, ADR-0153 point 17).
    mutating func reply(
        _ payload: [UInt8], from source: HostAddress, to guest: HostAddress, port: UInt16, policy: CompiledPolicy,
        hosts: CompiledHosts, names: inout NameMap,
        now: UInt64, records: inout [EgressRecord], machine: VirtualMachineID
    ) -> ReplyAction {
        guard let id = DNSMessage.id(of: payload) else { return .drop }
        let key = PendingKey(guest: guest, guestPort: port, id: id)
        guard let entry = pending.removeValue(forKey: key) else {
            return policy.mode == .open ? .pass : .drop
        }
        upstreamSilent = false
        guard var message = try? DNSMessage.parse(payload), message.isResponse,
            message.questions == entry.query.questions, let asked = Self.asked(in: message)
        else {
            return .replace(
                payload: DNSMessage.answer(to: entry.query, code: DNSMessage.ResponseCode.serverFailure).encoded(
                    limit: Self.size(offeredBy: entry.query)), from: entry.server)
        }
        guard case .name(let name) = asked else {
            return rootReply(payload, from: source, entry: entry, policy: policy, records: &records, machine: machine)
        }
        let bound = Self.bound(message, to: .name(name), policy: policy, hosts: hosts)
        names.bind(name, to: bound.addresses, at: now)
        let type = Self.typeName(entry.query.questions[0].type)
        records.append(
            .dns(
                name.text, type: type, decision: .allowed, reason: policy.mode == .open ? .open : .rule,
                answers: bound.addresses.map(\.description), ttl: bound.message.answers.map { Int($0.ttl) }.min(),
                rule: entry.rule, machine: machine))
        records += Self.rebinding(name, type: type, bound, rule: entry.rule, machine: machine)
        guard policy.mode == .allowlist else {
            return entry.server == source ? .pass : .replace(payload: payload, from: entry.server)
        }
        message = bound.message
        if bound.edited, entry.query.edns != nil {
            message.edns = DNSMessage.EDNS(
                payloadSize: UInt16(DNSMessage.maximumUDP), version: 0, dnssecOK: false,
                options: [(code: 15, data: [0, UInt8(DNSMessage.ExtendedError.forged)])])
        }
        return .replace(payload: message.encoded(limit: Self.size(offeredBy: entry.query)), from: entry.server)
    }

    // The root's answer binds no address; a policy that changed meanwhile answers it as it would now.
    private func rootReply(
        _ payload: [UInt8], from source: HostAddress, entry: Pending, policy: CompiledPolicy,
        records: inout [EgressRecord], machine: VirtualMachineID
    ) -> ReplyAction {
        let limit = Self.size(offeredBy: entry.query)
        guard policy.mode == .open else {
            return .replace(
                payload: Self.refusedRoot(
                    entry.query, policy: policy, records: &records, machine: machine, limit: limit),
                from: entry.server)
        }
        records.append(
            .dns(
                AskedName.root.text, type: Self.typeName(entry.query.questions[0].type), decision: .allowed,
                reason: .open, rule: entry.rule, machine: machine))
        return entry.server == source ? .pass : .replace(payload: payload, from: entry.server)
    }

    // The root's question under a policy that is not open: empty under an allowlist with a name rule, else NXDOMAIN.
    static func refusedRoot(
        _ query: DNSMessage, policy: CompiledPolicy, records: inout [EgressRecord], machine: VirtualMachineID,
        limit: Int
    ) -> [UInt8] {
        let code =
            policy.answerForRoot() == .noData ? DNSMessage.ResponseCode.noError : DNSMessage.ResponseCode.nameError
        records.append(
            .dns(
                AskedName.root.text, type: typeName(query.questions[0].type), decision: .refused,
                reason: policy.mode == .blocked ? .blockedMode : .noRule, machine: machine))
        return DNSMessage.answer(to: query, code: code).encoded(limit: limit)
    }

    // Queries the proxy left unanswered past the wait, which the Mac's resolver answers instead, each counted until
    // `endResolving`.
    mutating func unanswered(at now: UInt64) -> [(PendingKey, Pending)] {
        let late = pending.filter { now &- $0.value.sentAt >= Self.upstreamWait }
        for key in late.keys { pending[key] = nil }
        if !late.isEmpty { upstreamSilent = true }
        resolving += late.count
        return late.map { ($0.key, $0.value) }
    }

    // A lookup through the Mac's resolver for a query over TCP, within the budget queries over UDP have.
    mutating func startResolving(at now: UInt64) -> Bool {
        guard limitAllows(at: now) else { return false }
        resolving += 1
        return true
    }

    mutating func endResolving() {
        resolving = max(0, resolving - 1)
    }

    mutating func forget() {
        pending = [:]
    }

    // The addresses the Mac's resolver gave for `name` that count for it: bound to it and its CNAME chain, and in
    // allowlist kept as a proxy's answer's are.
    static func addresses(
        of name: DomainName, in resolved: [ResolvedRecord], policy: CompiledPolicy, hosts: CompiledHosts
    ) -> [HostAddress] {
        let message = DNSMessage(
            id: 0, flags: 0x8000, questions: [], answers: converted(resolved), authority: [], additional: [], edns: nil)
        return bound(message, to: .name(name), policy: policy, hosts: hosts).addresses
    }

    static func converted(_ resolved: [ResolvedRecord]) -> [DNSMessage.Record] {
        resolved.map { record in
            var converted = DNSMessage.Record(
                name: record.name, type: record.type, recordClass: 1, ttl: record.ttl, data: record.data)
            if record.type == DNSMessage.RecordType.cname {
                var reader = DNSMessage.Reader(bytes: record.data)
                converted.target = try? reader.name()
            }
            return converted
        }
    }

    // The answer the Mac's resolver gave, in the query's terms, marked `reduced` in the log.
    static func answer(
        _ query: DNSMessage, from resolution: NameResolution, policy: CompiledPolicy, hosts: CompiledHosts,
        names: inout NameMap, now: UInt64, records: inout [EgressRecord], machine: VirtualMachineID, limit: Int
    ) -> [UInt8] {
        guard let asked = asked(in: query) else {
            return DNSMessage.answer(to: query, code: DNSMessage.ResponseCode.formatError).encoded(limit: limit)
        }
        if asked == .root, policy.mode != .open {
            return refusedRoot(query, policy: policy, records: &records, machine: machine, limit: limit)
        }
        let type = typeName(query.questions[0].type)
        let answer: DNSMessage
        var stripped: [EgressRecord] = []
        switch resolution {
        case .failed:
            answer = DNSMessage.answer(to: query, code: DNSMessage.ResponseCode.serverFailure)
        case .noSuchRecord:
            answer = DNSMessage.answer(to: query, code: DNSMessage.ResponseCode.noError)
        case .records(let resolved):
            var message = DNSMessage.answer(
                to: query, code: DNSMessage.ResponseCode.noError, records: converted(resolved))
            let bound = Self.bound(message, to: asked, policy: policy, hosts: hosts)
            message.answers = bound.message.answers
            answer = message
            if case .name(let name) = asked {
                names.bind(name, to: bound.addresses, at: now)
                stripped = rebinding(name, type: type, bound, rule: "reduced", machine: machine)
            }
        }
        records.append(
            .dns(
                asked.text, type: type, decision: .allowed, reason: .rule,
                answers: answer.answers.compactMap(address).map(\.description), rule: "reduced", machine: machine))
        records += stripped
        return answer.encoded(limit: limit)
    }

    struct Bound: Sendable {
        var message: DNSMessage
        // Anything was taken out.
        var edited: Bool
        var addresses: [HostAddress]
        // Addresses an allowlist does not keep, which a rebinding answer would hand the guest.
        var stripped: [HostAddress]
    }

    // Answers bound to the question's CNAME chain, TTLs capped; allowlist strips what keepsAnswer refuses.
    static func bound(_ message: DNSMessage, to asked: AskedName, policy: CompiledPolicy, hosts: CompiledHosts)
        -> Bound
    {
        var chain: Set<String> = [asked.owner]
        var kept: [DNSMessage.Record] = []
        var edited = false
        var addresses: [HostAddress] = []
        var stripped: [HostAddress] = []
        for record in message.answers {
            let owner = record.name.lowercased()
            guard chain.contains(owner), record.recordClass == 1 else {
                edited = true
                continue
            }
            var record = record
            record.ttl = min(record.ttl, maximumTTL)
            switch record.type {
            case DNSMessage.RecordType.cname:
                if let target = record.target?.lowercased() { chain.insert(target) }
                kept.append(record)
            case DNSMessage.RecordType.a, DNSMessage.RecordType.aaaa:
                guard let address = address(record) else {
                    edited = true
                    continue
                }
                if policy.mode == .allowlist, !policy.keepsAnswer(address, hosts: hosts) {
                    edited = true
                    stripped.append(address)
                    continue
                }
                addresses.append(address)
                kept.append(record)
            default:
                kept.append(record)
            }
        }
        var result = message
        result.answers = kept
        result.authority = message.authority.filter { $0.type == DNSMessage.RecordType.soa }.map {
            var record = $0
            record.ttl = min(record.ttl, maximumTTL)
            return record
        }
        result.additional = []
        return Bound(message: result, edited: edited, addresses: addresses, stripped: stripped)
    }

    // The addresses an answer lost to the rebinding check, refused under the name that gave them.
    static func rebinding(
        _ name: DomainName, type: String, _ bound: Bound, rule: String?, machine: VirtualMachineID
    ) -> [EgressRecord] {
        guard !bound.stripped.isEmpty else { return [] }
        return [
            .dns(
                name.text, type: type, decision: .refused, reason: .rebinding,
                answers: bound.stripped.map(\.description), rule: rule, machine: machine)
        ]
    }

    static func address(_ record: DNSMessage.Record) -> HostAddress? {
        switch (record.type, record.data.count) {
        case (DNSMessage.RecordType.a, 4):
            .v4(record.data.reduce(0) { $0 << 8 | UInt32($1) })
        case (DNSMessage.RecordType.aaaa, 16):
            .v6(IPv6Bits(record.data))
        default:
            nil
        }
    }

    struct Local {
        var answer: DNSMessage
        var decision: EgressRecord.Decision
        var reason: EgressReason
    }

    // `.local` and link-local reverse zones NXDOMAIN, `resolver.arpa` NODATA (RFC 9462 6.4), `localhost` the loopback
    // addresses (RFC 6761 6.3), never asked of anyone.
    static func local(_ query: DNSMessage, name: DomainName, policy: CompiledPolicy) -> Local? {
        guard name.isLocallyServed else { return nil }
        let type = query.questions[0].type
        if name.isWithin(localhost) {
            var records: [DNSMessage.Record] = []
            if type == DNSMessage.RecordType.a {
                records = [
                    DNSMessage.Record(name: name.text, type: type, recordClass: 1, ttl: 300, data: [127, 0, 0, 1])
                ]
            } else if type == DNSMessage.RecordType.aaaa {
                records = [
                    DNSMessage.Record(
                        name: name.text, type: type, recordClass: 1, ttl: 300,
                        data: Array(repeating: 0, count: 15) + [1])
                ]
            }
            return Local(
                answer: DNSMessage.answer(to: query, code: DNSMessage.ResponseCode.noError, records: records),
                decision: .allowed, reason: .localName)
        }
        if name.isResolverArpa {
            return Local(
                answer: DNSMessage.answer(to: query, code: DNSMessage.ResponseCode.noError), decision: .refused,
                reason: .localName)
        }
        return Local(
            answer: DNSMessage.answer(to: query, code: DNSMessage.ResponseCode.nameError), decision: .refused,
            reason: .localName)
    }

    // The size a UDP answer fits: 512 without EDNS, the offer up to 1232 with it (RFC 6891 7).
    static func size(offeredBy query: DNSMessage) -> Int {
        guard let edns = query.edns else { return DNSMessage.classicUDP }
        return min(max(Int(edns.payloadSize), DNSMessage.classicUDP), DNSMessage.maximumUDP)
    }

    static func typeName(_ type: UInt16) -> String {
        switch type {
        case DNSMessage.RecordType.a: "A"
        case DNSMessage.RecordType.aaaa: "AAAA"
        case DNSMessage.RecordType.cname: "CNAME"
        case DNSMessage.RecordType.https: "HTTPS"
        case DNSMessage.RecordType.svcb: "SVCB"
        case DNSMessage.RecordType.ns: "NS"
        case DNSMessage.RecordType.soa: "SOA"
        case 15: "MX"
        case 16: "TXT"
        case 12: "PTR"
        case 33: "SRV"
        default: "TYPE\(type)"
        }
    }

    private static let localhost = (try? DomainName("localhost")) ?? { preconditionFailure("localhost") }()

    private mutating func limitAllows(at now: UInt64) -> Bool {
        let thisSecond = now / 1_000_000_000
        if thisSecond != second {
            second = thisSecond
            startsThisSecond = 0
        }
        guard pending.count + resolving < Self.inFlightLimit, startsThisSecond < Self.startsPerSecond else {
            return false
        }
        startsThisSecond += 1
        return true
    }
}

extension AskedName {
    // The owner name its records carry: the root's is empty.
    var owner: String {
        switch self {
        case .root: ""
        case .name(let name): name.text
        }
    }

    func answer(under policy: CompiledPolicy) -> CompiledPolicy.NameAnswer {
        switch self {
        case .root: policy.answerForRoot()
        case .name(let name): policy.answer(for: name)
        }
    }
}
