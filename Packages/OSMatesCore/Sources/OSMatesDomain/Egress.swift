import Foundation

// A machine's egress policy: open allows everything, allowlist what a rule allows, blocked nothing (ADR-0086).
public struct EgressPolicy: Codable, Hashable, Sendable, CustomStringConvertible {
    public static let maximumRules = 512

    public var mode: EgressMode
    // A set: a flow goes when any rule allows it, and a rule given twice counts once.
    public var rules: [EgressRule]

    public static let open = EgressPolicy(mode: .open)
    public static let blocked = EgressPolicy(mode: .blocked)

    public init(mode: EgressMode, rules: [EgressRule] = []) {
        self.mode = mode
        self.rules = Self.distinct(rules)
    }

    public func validate() throws(EgressRuleError) {
        guard Self.distinct(rules).count <= Self.maximumRules else { throw .tooManyRules(rules.count) }
    }

    // Allowlist and blocked: every frame crosses the worker's filter, and a Virtualization.framework run starts on it.
    public var isFiltering: Bool { mode != .open }

    // Presets in place of their rules, each rule once.
    public var expandedRules: [EgressRule] {
        Self.distinct(rules.flatMap { rule in rule.preset?.rules ?? [rule] })
    }

    public var description: String {
        switch mode {
        case .open, .blocked: mode.rawValue
        case .allowlist where rules.isEmpty: "allowlist without rules"
        case .allowlist: "allowlist: " + rules.map(\.description).joined(separator: ", ")
        }
    }

    static func distinct(_ rules: [EgressRule]) -> [EgressRule] {
        var seen: Set<EgressRule> = []
        return rules.filter { seen.insert($0).inserted }
    }
}

public enum EgressMode: String, Codable, Hashable, Sendable, CaseIterable, Comparable {
    case open, allowlist, blocked

    // How much it lets out: open the most.
    var width: Int {
        switch self {
        case .open: 2
        case .allowlist: 1
        case .blocked: 0
        }
    }

    public static func < (lhs: EgressMode, rhs: EgressMode) -> Bool {
        lhs.width < rhs.width
    }

    // What the app shows.
    public var title: String {
        switch self {
        case .open: "Open"
        case .allowlist: "Allowed Destinations Only"
        case .blocked: "Blocked"
        }
    }
}

public enum EgressTransport: String, Codable, Hashable, Sendable, CaseIterable {
    case tcp, udp
}

public struct PortRange: Hashable, Sendable, CustomStringConvertible {
    public let lower: UInt16
    public let upper: UInt16

    public init?(_ lower: UInt16, _ upper: UInt16? = nil) {
        let upper = upper ?? lower
        guard lower >= 1, lower <= upper else { return nil }
        self.lower = lower
        self.upper = upper
    }

    public func contains(_ port: UInt16) -> Bool {
        (lower...upper).contains(port)
    }

    public var description: String {
        lower == upper ? "\(lower)" : "\(lower)-\(upper)"
    }
}

// A name or its subdomains, an address range, the Mac at any non-loopback address, or a preset.
public enum EgressDestination: Hashable, Sendable {
    case name(DomainPattern)
    case addresses(IPRange)
    case host
    case preset(EgressPreset)
}

// `[tcp |udp ]destination[:ports]`, as `example.com`, `tcp host:8080`, `udp 10.0.0.0/8:53`, `[2001:db8::/32]:443` or
// `preset:packages`. Without ports a name allows TCP 80 and 443 and a range every TCP and UDP port; `host` needs ports.
public struct EgressRule: Hashable, Sendable, CustomStringConvertible {
    public let transport: EgressTransport?
    public let destination: EgressDestination
    public let ports: [PortRange]?

    public init(transport: EgressTransport? = nil, destination: EgressDestination, ports: [PortRange]? = nil)
        throws(EgressRuleError)
    {
        switch destination {
        case .preset where transport != nil || ports != nil:
            throw .presetTakesNothing
        case .host where ports == nil:
            throw .hostNeedsPorts
        case .name(let pattern):
            if pattern.name.isLocallyServed {
                throw .locallyServed(pattern.description)
            }
            if case .subdomains(let name) = pattern, name.labels.count < 2 {
                throw .wildcardTooWide(pattern.description)
            }
            if transport == .udp, ports == nil {
                throw .udpNameNeedsPorts(pattern.description)
            }
        case .addresses(let range):
            if let refusal = HostBoundary.ruleRefusal(range) { throw refusal }
        default:
            break
        }
        self.transport = transport
        self.destination = destination
        self.ports = ports
    }

    public init(_ text: some StringProtocol) throws(EgressRuleError) {
        var rest = Substring(text.trimmingCharacters(in: .whitespaces))
        guard !rest.isEmpty else { throw .empty }
        var transport: EgressTransport?
        for candidate in EgressTransport.allCases where rest.lowercased().hasPrefix(candidate.rawValue + " ") {
            transport = candidate
            rest = rest.dropFirst(candidate.rawValue.count).drop { $0 == " " }
        }
        let lowered = rest.lowercased()
        if lowered.hasPrefix("preset:") {
            guard let preset = EgressPreset(rawValue: String(lowered.dropFirst("preset:".count))) else {
                throw .unknownPreset(String(rest.dropFirst("preset:".count)))
            }
            try self.init(transport: transport, destination: .preset(preset))
            return
        }
        let destinationText: Substring
        var portsText: Substring?
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else { throw .badDestination(String(rest)) }
            destinationText = rest[rest.index(after: rest.startIndex)..<close]
            let after = rest[rest.index(after: close)...]
            if !after.isEmpty {
                guard after.hasPrefix(":") else { throw .badDestination(String(rest)) }
                portsText = after.dropFirst()
            }
            guard IPRange(destinationText)?.isIPv6 == true else { throw .badDestination(String(destinationText)) }
        } else {
            let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count <= 2 else { throw .ipv6WithoutBrackets(String(rest)) }
            destinationText = parts[0]
            portsText = parts.count == 2 ? parts[1] : nil
        }
        let ports = try portsText.map(Self.ports)
        let destination: EgressDestination
        if destinationText.lowercased() == "host" {
            destination = .host
        } else if let range = IPRange(destinationText) {
            guard rest.hasPrefix("[") == range.isIPv6 else { throw .ipv6WithoutBrackets(String(rest)) }
            destination = .addresses(range)
        } else if destinationText.contains("*"),
            !destinationText.hasPrefix("*.")
                || destinationText.dropFirst(2)
                    .contains("*")
        {
            throw .badWildcard(String(destinationText))
        } else {
            do {
                destination = .name(try DomainPattern(destinationText))
            } catch {
                throw .badName(error)
            }
        }
        try self.init(transport: transport, destination: destination, ports: ports)
    }

    private static func ports(_ text: Substring) throws(EgressRuleError) -> [PortRange] {
        guard !text.isEmpty else { throw .badPorts(String(text)) }
        var ranges: [PortRange] = []
        for part in text.split(separator: ",", omittingEmptySubsequences: false) {
            let bounds = part.split(separator: "-", omittingEmptySubsequences: false)
            guard (1...2).contains(bounds.count),
                bounds.allSatisfy({ !$0.isEmpty && $0.count <= 5 && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
                let lower = UInt16(bounds[0]), let upper = bounds.count == 2 ? UInt16(bounds[1]) : lower
            else { throw .badPorts(String(part)) }
            guard let range = PortRange(lower, upper) else { throw .badPorts(String(part)) }
            ranges.append(range)
        }
        return ranges
    }

    public var preset: EgressPreset? {
        if case .preset(let preset) = destination { preset } else { nil }
    }

    public var isNameRule: Bool {
        if case .name = destination { true } else { false }
    }

    // Whether the rule lets a flow of this transport to this port go, before what its destination says.
    public func allows(_ flowTransport: EgressTransport, port: UInt16) -> Bool {
        if let transport, transport != flowTransport { return false }
        if let ports { return ports.contains { $0.contains(port) } }
        switch destination {
        case .name: return flowTransport == .tcp && (port == 80 || port == 443)
        case .addresses: return true
        case .host, .preset: return false
        }
    }

    public var description: String {
        let destination =
            switch self.destination {
            case .name(let pattern): pattern.description
            case .addresses(let range): range.isIPv6 ? "[\(range)]" : range.description
            case .host: "host"
            case .preset(let preset): "preset:\(preset.rawValue)"
            }
        return (transport.map { $0.rawValue + " " } ?? "") + destination
            + (ports.map { ":" + $0.map(\.description).joined(separator: ",") } ?? "")
    }
}

extension EgressRule: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        do {
            try self.init(text)
        } catch {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: error.description)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

public enum EgressRuleError: Error, Hashable, Sendable, CustomStringConvertible {
    case empty
    case badName(DomainNameError)
    case badDestination(String)
    case badWildcard(String)
    case wildcardTooWide(String)
    case ipv6WithoutBrackets(String)
    case badPorts(String)
    case hostNeedsPorts
    case udpNameNeedsPorts(String)
    case unknownPreset(String)
    case presetTakesNothing
    case locallyServed(String)
    case tooManyRules(Int)
    case loopback(String)
    case notADestination(String)

    public var description: String {
        switch self {
        case .empty: "the rule is empty"
        case .badName(let error): error.description
        case .badDestination(let text): "\(text) is not a name, an address range, host or a preset"
        case .badWildcard(let text): "\(text): a wildcard is * followed by a dot at the start of the name"
        case .wildcardTooWide(let text): "\(text): a wildcard needs at least two labels after *."
        case .ipv6WithoutBrackets(let text): "\(text): write an IPv6 range in brackets, as [2001:db8::/32]:443"
        case .badPorts(let text): "\(text) is not a port or a range of ports from 1 to 65535"
        case .hostNeedsPorts: "host needs its ports, as host:8080"
        case .udpNameNeedsPorts(let name): "udp \(name) needs its ports"
        case .unknownPreset(let name):
            "there is no preset \(name); the presets are "
                + EgressPreset.allCases.map(\.rawValue).joined(separator: ", ")
        case .presetTakesNothing: "a preset takes no protocol or ports"
        case .locallyServed(let name): "\(name) is answered on the machine's network and is not a rule"
        case .tooManyRules(let count): "a policy has at most \(EgressPolicy.maximumRules) rules, not \(count)"
        case .loopback(let text):
            "\(text): a guest never reaches the Mac's loopback; have the service listen on another address and allow "
                + "host:<port>"
        case .notADestination(let text): "\(text) is not a destination"
        }
    }
}

// Rule lists that ship with the app and change with its releases.
public enum EgressPreset: String, Codable, Hashable, Sendable, CaseIterable {
    // Language registries and the Debian and Ubuntu archives.
    case packages
    // GitHub's web, content, package and SSH hosts; not `*.github.io`, whose sites are anyone's.
    case github
    case models

    public var rules: [EgressRule] {
        texts.map { text in
            guard let rule = try? EgressRule(text) else { preconditionFailure("\(text) is a rule") }
            return rule
        }
    }

    private var texts: [String] {
        switch self {
        case .packages:
            [
                "registry.npmjs.org", "pypi.org", "files.pythonhosted.org", "crates.io", "index.crates.io",
                "static.crates.io", "proxy.golang.org", "sum.golang.org", "rubygems.org", "index.rubygems.org",
                "repo.maven.apache.org", "repo1.maven.org", "api.nuget.org", "deb.debian.org", "security.debian.org",
                "ports.ubuntu.com",
            ]
        case .github:
            [
                "github.com", "*.github.com", "*.githubusercontent.com", "*.githubassets.com", "ghcr.io", "*.ghcr.io",
                "mavenregistryv2prod.blob.core.windows.net", "npmregistryv2prod.blob.core.windows.net",
                "nugetregistryv2prod.blob.core.windows.net", "rubygemsregistryv2prod.blob.core.windows.net",
                "tcp github.com:22",
                // Schannel checks revocation: the chains' OCSP, CRL and issuer hosts, and Windows' root list.
                "ocsp.sectigo.com", "crl.sectigo.com", "crt.sectigo.com", "ocsp.usertrust.com", "crl.usertrust.com",
                "yr1.c.lencr.org", "yr1.i.lencr.org", "yr.c.lencr.org", "yr.i.lencr.org", "x1.c.lencr.org",
                "x1.i.lencr.org", "ctldl.windowsupdate.com",
            ]
        case .models:
            ["api.anthropic.com", "api.openai.com", "generativelanguage.googleapis.com"]
        }
    }

    // What the Network pane says each covers.
    public var summary: String {
        switch self {
        case .packages:
            "npm, PyPI, crates.io, Go modules, RubyGems, Maven Central, NuGet and the Debian and Ubuntu archives"
        case .github: "GitHub's website, raw content, packages and ssh"
        case .models: "the Anthropic, OpenAI and Gemini APIs"
        }
    }
}

// A change to a policy, from the person or an agent: a mode, rules to add or remove, or a whole policy.
public enum EgressEdit: Codable, Hashable, Sendable, CustomStringConvertible {
    case mode(EgressMode)
    case allow([EgressRule])
    case remove([EgressRule])
    case replace(EgressPolicy)
    // An agent's ask for one rule, which only the person's answer adds (ADR-0242).
    case request(EgressRequest)

    public func applied(to policy: EgressPolicy) -> EgressPolicy {
        switch self {
        case .mode(let mode): EgressPolicy(mode: mode, rules: policy.rules)
        case .allow(let rules): EgressPolicy(mode: policy.mode, rules: policy.rules + rules)
        case .request(let request): EgressPolicy(mode: policy.mode, rules: policy.rules + [request.rule])
        case .remove(let rules): EgressPolicy(mode: policy.mode, rules: policy.rules.filter { !rules.contains($0) })
        case .replace(let replacement): replacement
        }
    }

    // The result lets out nothing the current policy does not, which an agent may ask for (ADR-0086 decision 13).
    public func narrows(_ policy: EgressPolicy) -> Bool {
        let result = applied(to: policy)
        guard result.mode <= policy.mode else { return false }
        // A rule added under Open or Blocked would apply once the person picks an allowlist, so only a step down from
        // Open adds one.
        return Set(result.rules).isSubset(of: Set(policy.rules)) || (policy.mode == .open && result.mode < .open)
    }

    public var description: String {
        switch self {
        case .mode(let mode): "egress \(mode.rawValue)"
        case .allow(let rules): "egress allows " + rules.map(\.description).joined(separator: ", ")
        case .remove(let rules): "egress no longer allows " + rules.map(\.description).joined(separator: ", ")
        case .replace(let policy): "egress \(policy)"
        case .request(let request): "egress request for \(request.rule): \(GuestText.inlineEscaped(request.reason))"
        }
    }
}

extension EgressEdit: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case mode, allow, remove, replace, request
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .mode: .mode
        case .allow: .allow
        case .remove: .remove
        case .replace: .replace
        case .request: .request
        }
    }
}

// The reason is the agent's own words, shown escaped to the person (ADR-0242).
public struct EgressRequest: Codable, Hashable, Sendable {
    public static let maximumReason = 500

    public var rule: EgressRule
    public var reason: String

    public init(rule: EgressRule, reason: String) {
        self.rule = rule
        self.reason = reason
    }

    // The person answers one destination at a time: a preset or a range is theirs to add in Network settings.
    public func validate() throws(EgressRequestError) {
        switch rule.destination {
        case .preset:
            throw .notOneDestination(rule.description)
        case .addresses(let range) where range.prefixLength < range.address.bytes.count * 8:
            throw .notOneDestination(rule.description)
        case .name, .addresses, .host:
            break
        }
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw .noReason }
        guard trimmed.count <= Self.maximumReason else { throw .reasonTooLong(trimmed.count) }
    }
}

public enum EgressRequestError: Error, Hashable, Sendable, CustomStringConvertible {
    case notOneDestination(String)
    case noReason
    case reasonTooLong(Int)

    public var description: String {
        switch self {
        case .notOneDestination(let rule):
            "A request names one destination, a name or an address; \(rule) covers more, which only the person adds."
        case .noReason: "A request says why the machine needs the destination."
        case .reasonTooLong(let count):
            "A request's reason is at most \(EgressRequest.maximumReason) characters; this one has \(count)."
        }
    }
}

// How a change reached the machine: in its filter or with nothing to do, its network taken off (a restart by OSMates
// applies an allowlist then), or recorded for its next start.
public enum EgressApplied: String, Codable, Hashable, Sendable, CaseIterable {
    case live
    case detached
    case detachedUntilRestart
    case atNextStart

    public var restartNeeded: Bool { self == .detachedUntilRestart }
}

// Why the filter let a flow or a name go, or refused it.
public enum EgressReason: String, Codable, Hashable, Sendable, CaseIterable {
    case open
    case rule
    case noRule = "no_rule"
    case unresolved
    case nameMismatch = "name_mismatch"
    case addressMismatch = "address_mismatch"
    case noServerName = "no_server_name"
    case notInspectable = "not_inspectable"
    case rebinding
    case blockedMode = "blocked_mode"
    case policyChanged = "policy_changed"
    case localName = "local_name"
    case spoofed
    case limit
    case link
    case detached
    case loopback
    case host
    // ADR-0160: a request the credential proxy sent on to a granted host, the proxy's own refusals, and UDP the filter
    // refused there.
    case credential
    case grantEnded = "grant_ended"
    case refusedRequest = "refused_request"
    case upstream

    public var spoken: String {
        switch self {
        case .open: "open"
        case .rule: "a rule allows it"
        case .noRule: "no rule allows it"
        case .unresolved: "OSMates did not resolve the name to that address"
        case .nameMismatch: "the name on the wire is not allowed or not at that address"
        case .addressMismatch: "the address is not the name's"
        case .noServerName: "the TLS hello names no server"
        case .notInspectable: "the bytes are not a TLS hello or an HTTP request"
        case .rebinding: "the answer named an address that is not globally reachable"
        case .blockedMode: "the machine is blocked"
        case .policyChanged: "the policy changed"
        case .localName: "the name is answered on the machine's network"
        case .spoofed: "the guest sent from an address that is not its own"
        case .limit: "a limit was reached"
        case .link: "the frame broke a link-layer check"
        case .detached: "the network is off"
        case .loopback: "the Mac's loopback is never reached"
        case .host: "the Mac is reached only through host rules"
        case .credential: "a credential is granted for the host"
        case .grantEnded: "the request carries the placeholder of a grant that ended"
        case .refusedRequest: "the request is ambiguous or names another host"
        case .upstream: "the service could not be reached under the machine's network access"
        }
    }
}

// A flow or a name the filter refused, coalesced: the first for a destination at once, then at most one a destination
// every 30 seconds and 20 a minute a machine.
public struct EgressBlock: Codable, Hashable, Sendable, CustomStringConvertible {
    public var destination: String
    public var port: UInt16?
    public var transport: EgressTransport?
    public var reason: EgressReason
    public var count: Int

    public init(
        destination: String, port: UInt16? = nil, transport: EgressTransport? = nil, reason: EgressReason,
        count: Int = 1
    ) {
        self.destination = destination
        self.port = port
        self.transport = transport
        self.reason = reason
        self.count = count
    }

    public var description: String {
        text.description
    }

    // The refusal is the machine's network access doing what it was set to, not a fault on the way (ADR-0242).
    public var text: HostText {
        "its network access refused \(host: transport.map { "\($0.rawValue) " } ?? "")\(guest: destination)"
            + "\(host: port.map { ":\($0)" } ?? "") on purpose: \(host: reason.spoken)"
            + "\(host: count > 1 ? " (\(count) times)" : "")"
    }
}

// A policy change as the events record it.
public struct EgressChange: Codable, Hashable, Sendable, CustomStringConvertible {
    public var mode: EgressMode
    // Nil while the machine does not run.
    public var path: EgressPath?
    public var restartNeeded: Bool

    public init(mode: EgressMode, path: EgressPath? = nil, restartNeeded: Bool = false) {
        self.mode = mode
        self.path = path
        self.restartNeeded = restartNeeded
    }

    public var description: String {
        "network access \(mode.rawValue)" + (path.map { " on the \($0.rawValue) path" } ?? "")
            + (restartNeeded ? "; it applies once OSMates restarts the machine" : "")
    }
}

// A machine's policy, and while it runs its path, its state and what its filter counted.
public struct EgressStatus: Codable, Hashable, Sendable {
    public var policy: EgressPolicy
    public var path: EgressPath?
    public var run: EgressRunState?
    // An allowlist on a run whose network is off waits for a restart by OSMates.
    public var restartNeeded: Bool
    // A Virtualization.framework run, whose path its policy picks again at the next start; an engine run is filtered
    // on every start.
    public var pathFollowsPolicy: Bool
    // Flows and names since the run began; zero on a direct run, whose frames never reach OSMates.
    public var allowed: Int
    public var refused: Int
    public var lastRefusal: EgressBlock?
    // How the last change applied, in the answer to that change.
    public var applied: EgressApplied?
    // The shared or host-only network a run is on; nil on NAT, which a direct run takes from Virtualization.framework.
    public var sharedNetwork: String?

    public init(
        policy: EgressPolicy, path: EgressPath? = nil, run: EgressRunState? = nil, restartNeeded: Bool = false,
        pathFollowsPolicy: Bool = false, allowed: Int = 0, refused: Int = 0, lastRefusal: EgressBlock? = nil,
        applied: EgressApplied? = nil, sharedNetwork: String? = nil
    ) {
        self.policy = policy
        self.path = path
        self.run = run
        self.restartNeeded = restartNeeded
        self.pathFollowsPolicy = pathFollowsPolicy
        self.allowed = allowed
        self.refused = refused
        self.lastRefusal = lastRefusal
        self.applied = applied
        self.sharedNetwork = sharedNetwork
    }

    // A filtered Virtualization.framework run set to Open lets everything through at the relay's speed until its next
    // start, which the Network pane offers.
    public var slowUntilRestart: Bool {
        pathFollowsPolicy && run == .filtered && policy.mode == .open
    }

    // By the run's path and mode now, or for the next start (ADR-0153 point 11).
    public func macReach(atNextStart: Bool) -> MacReach {
        if atNextStart || run == nil {
            return pathFollowsPolicy && policy.mode == .open ? .kernel : MacReach(filtered: policy)
        }
        switch run {
        case .direct?: return .kernel
        case .detached?: return .none
        default: return MacReach(filtered: policy)
        }
    }

    // The run's sentence, then its next start's when that differs.
    public var macReachLines: (now: MacReach?, atNextStart: MacReach?) {
        let next = macReach(atNextStart: true)
        guard run != nil else { return (nil, next) }
        let now = macReach(atNextStart: false)
        return (now, next != now ? next : nil)
    }
}

// What a guest reaches of the Mac's services (ADR-0153 point 11).
public enum MacReach: String, Codable, Hashable, Sendable, CaseIterable {
    // A filtered run in Open.
    case allButLoopback
    // An allowlist with a `host` rule.
    case onlyHostRules
    // An allowlist without one, blocked, or a network that is off.
    case none
    // A direct run, which macOS's kernel alone keeps off loopback.
    case kernel

    init(filtered policy: EgressPolicy) {
        switch policy.mode {
        case .open: self = .allButLoopback
        case .allowlist: self = policy.expandedRules.contains { $0.destination == .host } ? .onlyHostRules : .none
        case .blocked: self = .none
        }
    }

    public var sentence: String {
        switch self {
        case .allButLoopback: "It reaches this Mac's services at every address but loopback."
        case .onlyHostRules: "It reaches this Mac only through its host rules, never its loopback."
        case .none: "It reaches none of this Mac's services."
        case .kernel:
            "macOS drops its packets to 127.0.0.0/8, but services on ::1 can receive its datagrams and services on "
                + "other loopback addresses its connections."
        }
    }
}

// A running worker's policy and its revision there, which each change and each settling moves on (ADR-0086).
public struct AppliedEgress: Codable, Hashable, Sendable {
    public var policy: EgressPolicy
    public var revision: Int

    public init(policy: EgressPolicy, revision: Int) {
        self.policy = policy
        self.revision = revision
    }
}
