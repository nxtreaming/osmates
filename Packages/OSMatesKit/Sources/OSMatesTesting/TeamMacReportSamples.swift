import Foundation
import OSMatesDomain

// Reports to a team with every field set and with none of the optional ones (ADR-0239).
public enum TeamMacReportSamples {
    public static let team: AccountTeamID = {
        guard let team = AccountTeamID("team_01jbvh7pn9e3sv4bzq4rqk4kzh") else { preconditionFailure("a team's ID") }
        return team
    }()

    public static let full = TeamMacReport(
        id: "0193a6f2-5b7c-7d1e-8f00-123456789abc", app: .init(version: "0.4.0", channel: .beta), edition: .team,
        macOS: "27.0.1 (26A434)", model: "Mac16,10", memoryGiB: 32, libraryFreeGB: 180, secureEnclave: true,
        managedKeys: [
            .init(name: .allowShares, valueSHA256: String(repeating: "a", count: 64)),
            .init(name: .imageRepositories, valueSHA256: String(repeating: "b", count: 64)),
        ], managedProblems: 1, auditExport: .init(lastDay: "2026-12-05", ok: true), ephemeralMachines: 2,
        machines: [
            .init(
                id: String(repeating: "1", count: 64), system: .macos, version: "27.0.1 (26A434)",
                source: .restoreImage, egress: .allowlist, shares: false, clipboard: .off, sandbox: .agentSandbox,
                cpus: 4, memoryMiB: 8192, diskGiB: 80),
            .init(
                id: String(repeating: "2", count: 64), system: .linux, version: "13", source: .catalog,
                catalogImage: "debian-13", egress: .open, shares: true, clipboard: .both, cpus: 2, memoryMiB: 4096,
                diskGiB: 64),
            .init(
                id: String(repeating: "3", count: 64), system: .linux, source: .registry,
                image: .init(
                    repository: "ghcr.io/acme/templates", digest: "sha256:" + String(repeating: "c", count: 64),
                    signerKeyID: String(repeating: "d", count: 64)),
                egress: .blocked, shares: false, clipboard: .toGuest, cpus: 2, memoryMiB: 4096, diskGiB: 32),
        ])

    public static let minimal = TeamMacReport(
        id: "0193a6f2-5b7c-7d1e-8f00-000000000000", app: .init(version: "0.4.0", channel: .stable), edition: .free,
        macOS: "26.4", model: "Mac15,3", memoryGiB: 8, libraryFreeGB: 0, secureEnclave: false)
}
