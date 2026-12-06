import Foundation
import OSMatesDomain

// What `osmates policy` prints of the keys osmatesd read from the organization's profile (ADR-0195).
public enum PolicyText {
    public static func lines(_ policy: ManagedPolicy) -> [String] {
        guard !policy.isEmpty || !policy.problems.isEmpty else {
            return ["No key of \(ManagedKey.domain) is managed on this Mac: your settings decide."]
        }
        var lines = ["Your organization manages these keys of \(ManagedKey.domain):"]
        for entry in policy.entries {
            lines.append("\(entry.key.rawValue): \(value(of: entry)) (\(entry.setting))")
        }
        lines += policy.problems.map { "Problem: \($0.description)" }
        return lines
    }

    static func value(of entry: ManagedEntry) -> String {
        if let allowed = entry.allowed { return String(allowed) }
        if let egress = entry.egress { return egress.rawValue }
        if let rules = entry.rules { return rules.isEmpty ? "none" : rules.joined(separator: ", ") }
        if let folder = entry.folder { return folder }
        if let count = entry.count { return String(count) }
        if let repositories = entry.repositories {
            return repositories.isEmpty ? "none" : repositories.joined(separator: ", ")
        }
        if let keys = entry.keys {
            return keys.isEmpty ? "none" : keys.map { "sha256:\($0.prefix(12))" }.joined(separator: ", ")
        }
        if let team = entry.team { return team }
        return ""
    }
}
