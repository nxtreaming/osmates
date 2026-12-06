import Foundation
import OSMatesDomain

// Reports to a team with every field set and with none of the optional ones (ADR-0239).
public enum TeamMacReportSamples {
    public static let team: AccountTeamID = {
        guard let team = AccountTeamID("team_01jbvh7pn9e3sv4bzq4rqk4kzh") else { preconditionFailure("a team's ID") }
        return team
    }()

    public static let full = TeamMacReport(
        id: "0193a6f2-5b7c-7d1e-8f00-123456789abc", team: team, day: "2026-12-06",
        app: .init(version: "0.4.0", channel: .beta, edition: .team, basis: .account),
        mac: .init(macOS: "27.0.1", model: "Mac16,10", memoryGiB: 32, libraryFreeGB: 180, secureEnclave: true),
        policy: .init(
            keys: [
                .init(key: .allowShares, sha256: String(repeating: "a", count: 64)),
                .init(key: .imageRepositories, sha256: String(repeating: "b", count: 64)),
            ], problems: 1),
        auditExport: .init(day: "2026-12-05", outcome: .exported), ephemeralMachines: 2,
        machines: [
            .init(
                id: String(repeating: "1", count: 64), system: .macOS, version: "27.0.1 (26A434)",
                source: .init(kind: .restoreImage), egress: .allowlist, shares: false, clipboard: .off,
                preset: .agentSandbox, cpus: 4, memory: 8 << 30, disk: 80 << 30),
            .init(
                id: String(repeating: "2", count: 64), system: .linux, version: "13",
                source: .init(kind: .catalog, image: "debian-13"), egress: .open, shares: true,
                clipboard: .both, cpus: 2, memory: 4 << 30, disk: 64 << 30),
            .init(
                id: String(repeating: "3", count: 64), system: .linux,
                source: .init(
                    kind: .registry, reference: "ghcr.io/acme/templates@sha256:" + String(repeating: "c", count: 64),
                    signer: String(repeating: "d", count: 64)),
                egress: .blocked, shares: false, clipboard: .toGuest, cpus: 2, memory: 4 << 30, disk: 32 << 30),
        ],
        omittedMachines: 3)

    public static let minimal = TeamMacReport(
        id: "0193a6f2-5b7c-7d1e-8f00-000000000000", team: team, day: "2026-12-06",
        app: .init(version: "0.4.0", channel: .release, edition: .free, basis: .account),
        mac: .init(macOS: "26.4", model: "Mac15,3", memoryGiB: 8, libraryFreeGB: nil, secureEnclave: false),
        policy: .init(keys: [], problems: 0))
}
