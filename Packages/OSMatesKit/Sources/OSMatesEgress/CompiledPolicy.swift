import Foundation
import OSMatesDomain

// A policy with its presets expanded and its ranges compiled, which a flow's first packet is checked against.
struct CompiledPolicy: Sendable {
    struct Rule: Sendable {
        var source: EgressRule
        var text: String
        var range: AddressRange?
    }

    let policy: EgressPolicy
    let rules: [Rule]

    init(_ policy: EgressPolicy) {
        self.policy = policy
        rules = policy.expandedRules.map { rule in
            var range: AddressRange?
            if case .addresses(let addresses) = rule.destination { range = AddressRange(addresses) }
            return Rule(source: rule, text: rule.description, range: range)
        }
    }

    var mode: EgressMode { policy.mode }

    enum Verdict: Hashable, Sendable {
        // A range or `host` rule allows it.
        case address(rule: String)
        // A name rule allows it through a name the worker answered for the address; 80 and 443 check the wire.
        case name(rule: String, name: DomainName)
        case refused(EgressReason)
    }

    // `host` rules alone decide the Mac's addresses, before ranges and names (ADR-0153 point 6).
    func verdict(
        to address: HostAddress, transport: EgressTransport, port: UInt16, destination: HostDestination,
        names: [DomainName]
    ) -> Verdict {
        switch mode {
        case .open: return destination == .never ? .refused(.loopback) : .address(rule: "open")
        case .blocked: return .refused(.blockedMode)
        case .allowlist: break
        }
        switch destination {
        case .never:
            return .refused(.loopback)
        case .host:
            let rule = rules.first { $0.source.destination == .host && $0.source.allows(transport, port: port) }
            return rule.map { .address(rule: $0.text) } ?? .refused(.host)
        case .elsewhere:
            break
        }
        // A range rule wins over a name rule, whose flows on 80 and 443 the wire then checks.
        var nameWouldAllow = false
        var byName: Verdict?
        for rule in rules where rule.source.allows(transport, port: port) {
            switch rule.source.destination {
            case .host:
                break
            case .addresses:
                if let range = rule.range, range.contains(address) { return .address(rule: rule.text) }
            case .name(let pattern):
                nameWouldAllow = true
                if byName == nil, let name = names.first(where: pattern.matches) {
                    byName = .name(rule: rule.text, name: name)
                }
            case .preset:
                break
            }
        }
        return byName ?? .refused(nameWouldAllow ? .unresolved : .noRule)
    }

    // A name on the wire for a flow: a rule allows it for the transport and port.
    func allowsName(_ name: DomainName, transport: EgressTransport, port: UInt16) -> String? {
        guard mode != .blocked else { return nil }
        guard mode == .allowlist else { return "open" }
        for rule in rules where rule.source.allows(transport, port: port) {
            if case .name(let pattern) = rule.source.destination, pattern.matches(name) { return rule.text }
        }
        return nil
    }

    enum NameAnswer: Hashable, Sendable {
        case allowed(rule: String)
        // A rule lies below the name, so it exists and has no data of its own to give (RFC 8020).
        case noData
        case refused
    }

    // What DNS answers for a name in allowlist: a name some rule names, whatever its ports.
    func answer(for name: DomainName) -> NameAnswer {
        switch mode {
        case .open: return .allowed(rule: "open")
        case .blocked: return .refused
        case .allowlist: break
        }
        var below = false
        for rule in rules {
            guard case .name(let pattern) = rule.source.destination else { continue }
            if pattern.matches(name) { return .allowed(rule: rule.text) }
            if pattern.liesBelow(name) { below = true }
        }
        return below ? .noData : .refused
    }

    // Every name lies below the root, so an allowlist with a name rule answers it empty (RFC 8020).
    func answerForRoot() -> NameAnswer {
        switch mode {
        case .open: return .allowed(rule: "open")
        case .blocked: return .refused
        case .allowlist:
            let namesSome = rules.contains { if case .name = $0.source.destination { true } else { false } }
            return namesSome ? .noData : .refused
        }
    }

    // A range allows an address an answer named, which rebinding's check then keeps.
    func keepsPrivate(_ address: HostAddress) -> Bool {
        rules.contains { $0.range?.contains(address) == true }
    }

    // Never loopback; the Mac's own under `host`; other private ones under a range (ADR-0153 point 17).
    func keepsAnswer(_ address: HostAddress, hosts: CompiledHosts) -> Bool {
        switch hosts.classify(address) {
        case .never: false
        case .host: rules.contains { $0.source.destination == .host }
        case .elsewhere: address.domain.isGloballyReachable || keepsPrivate(address)
        }
    }

    // An inbound connection from a peer on the network: a range rule for its address.
    func allowsPeer(_ address: HostAddress) -> Bool {
        mode == .open || (mode == .allowlist && keepsPrivate(address))
    }
}

// Which names the worker answered with which addresses, and until when: an address counts for a name for 5 minutes
// after the worker last answered the name, and while flows use it (ADR-0086 decision 9).
struct NameMap: Sendable {
    static let validity: UInt64 = 300 * 1_000_000_000
    static let limit = 65536

    private var names: [HostAddress: [DomainName: UInt64]] = [:]
    private var count = 0

    mutating func bind(_ name: DomainName, to addresses: [HostAddress], at now: UInt64) {
        for address in addresses {
            if names[address]?[name] == nil { count += 1 }
            names[address, default: [:]][name] = now &+ Self.validity
        }
        if count > Self.limit { expire(at: now) }
    }

    func names(for address: HostAddress, at now: UInt64) -> [DomainName] {
        guard let entries = names[address] else { return [] }
        return entries.compactMap { $0.value > now ? $0.key : nil }.sorted()
    }

    func addresses(of name: DomainName, at now: UInt64) -> [HostAddress] {
        names.compactMap { address, entries in (entries[name] ?? 0) > now ? address : nil }
    }

    func holds(_ name: DomainName, at address: HostAddress, now: UInt64) -> Bool {
        (names[address]?[name] ?? 0) > now
    }

    mutating func expire(at now: UInt64) {
        for (address, entries) in names {
            let kept = entries.filter { $0.value > now }
            names[address] = kept.isEmpty ? nil : kept
        }
        count = names.values.reduce(0) { $0 + $1.count }
    }
}
