import Foundation

// A new credential as the person describes it; osmatesd gives it its identifier and dates.
public struct CredentialRequest: Codable, Hashable, Sendable {
    public var name: String
    public var uses: [CredentialUse]
    public var variable: String?

    public init(name: String, uses: [CredentialUse], variable: String? = nil) {
        self.name = name
        self.uses = uses
        self.variable = variable
    }
}

// How long a grant lasts from the moment osmatesd makes it.
public enum CredentialLifetime: Codable, Hashable, Sendable {
    case duration(seconds: Int)
    case untilStop
    case always

    public static let standard = CredentialLifetime.duration(seconds: Int(CredentialExpiry.standard.components.seconds))

    public func expiry(from date: Date) throws(CredentialError) -> CredentialExpiry {
        switch self {
        case .duration(let seconds): try CredentialExpiry.after(.seconds(seconds), from: date)
        case .untilStop: .machineStop
        case .always: .never
        }
    }
}

public struct CredentialGrantRequest: Codable, Hashable, Sendable {
    public var credential: String
    public var machine: String
    public var lifetime: CredentialLifetime
    public var includesClones: Bool

    public init(
        credential: String, machine: String, lifetime: CredentialLifetime = .standard, includesClones: Bool = false
    ) {
        self.credential = credential
        self.machine = machine
        self.lifetime = lifetime
        self.includesClones = includesClones
    }
}

public enum CredentialRevocation: Codable, Hashable, Sendable {
    case machine(String)
    case all
}

extension EgressPolicy {
    // A connection by name to the host's port passes: Open, or a name rule of an allowlist for TCP to that port. A
    // range rule allows addresses, which a grant can't tell from a name (ADR-0086 decision 8).
    public func allows(_ host: CredentialHost) -> Bool {
        switch mode {
        case .open: return true
        case .blocked: return false
        case .allowlist: break
        }
        guard let name = try? DomainName(host.name) else { return false }
        return expandedRules.contains { rule in
            guard case .name(let pattern) = rule.destination else { return false }
            return rule.allows(.tcp, port: host.port) && pattern.matches(name)
        }
    }
}
