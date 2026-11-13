import Foundation

// What the guest agent says of the Mac's credential authority in its system's trust; only the guest's claim
// (ADR-0160).
public enum GuestTrustState: Codable, Hashable, Sendable {
    case trusted
    // A macOS guest holds the authority's file and waits for an administrator to trust it.
    case awaitingApproval
    // Taken out of the guest's trust, as the person asked.
    case removed
    // The guest can't trust it, in its words.
    case unavailable(reason: String)
}

// What osmatesd asks the agent: the authority's DER, trusted at once where the guest lets a service do it and, on
// macOS, after an administrator approves when `approve` is set; or the authority removed.
public enum GuestTrustRequest: Codable, Hashable, Sendable {
    case install(authority: Data, approve: Bool)
    case remove
}

// Where the agent writes the authority's PEM for programs with a trust list of their own, such as Node's
// NODE_EXTRA_CA_CERTS.
public enum GuestTrustFile {
    public static func path(for system: GuestOperatingSystem) -> String {
        switch system {
        case .linux, .freeBSD: "/etc/osmates/authority.pem"
        case .windows: #"C:\ProgramData\OSMates\authority.pem"#
        case .macOS: "/Library/Application Support/OSMates/authority.pem"
        }
    }
}

// What programs OSMates starts in a guest find (ADR-0160 point 4): each active grant's placeholder under its
// credential's variable, and Node's file of the authority; a variable the program's own request sets stays, compared
// without case in Windows.
public enum CredentialEnvironment {
    public static func adding(
        _ grants: [CredentialGrant], variables: [CredentialID: String], for system: GuestOperatingSystem,
        to environment: [String: String], at date: Date
    ) -> [String: String] {
        let active = grants.filter { $0.isActive(at: date) }
        guard !active.isEmpty else { return environment }
        var added = [Credential.trustFileVariable: GuestTrustFile.path(for: system)]
        for grant in active {
            if let variable = variables[grant.credential] {
                added[variable] = grant.placeholder
            }
        }
        let key: (String) -> String = { system == .windows ? $0.uppercased() : $0 }
        let own = Set(environment.keys.map(key))
        return environment.merging(added.filter { !own.contains(key($0.key)) }) { mine, _ in mine }
    }
}
