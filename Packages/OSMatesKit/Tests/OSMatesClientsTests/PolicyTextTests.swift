import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import Testing

// ADR-0195: `osmates policy` names each managed key with its value and what it governs, and a refusal exits 1 with the
// key's name and no command to run.
@Suite struct PolicyTextTests {
    @Test func anUnmanagedMacSaysThePersonDecides() {
        #expect(
            PolicyText.lines(.unmanaged) == [
                "No key of com.osmates.OSMates is managed on this Mac: your settings decide."
            ])
    }

    @Test func eachManagedKeyIsALineWithItsValue() throws {
        let policy = ManagedPolicy(
            shares: false, remoteLocal: true, requiredEgress: .allowlist,
            egressRules: [try EgressRule("preset:github")],
            problems: [
                ManagedProblem(key: .allowClipboard, reason: "holds a number, not a boolean, so it reads as false")
            ])

        #expect(
            PolicyText.lines(policy) == [
                "Your organization manages these keys of com.osmates.OSMates:",
                "AllowShares: false (shared folders)",
                "AllowRemoteLocal: true (MCP over HTTP on this Mac)",
                "RequiredEgress: allowlist (each machine's network access)",
                "EgressRules: preset:github (the destinations an allowlist may hold)",
                "Problem: AllowClipboard holds a number, not a boolean, so it reads as false.",
            ])
    }

    @Test func theTeamIsALineWithItsID() {
        var policy = ManagedPolicy()
        policy.organizationTeam = AccountTeamID("team_01jbvh7pn9e3sv4bzq4rqk4kzh")
        #expect(
            PolicyText.lines(policy).last
                == "OrganizationTeam: team_01jbvh7pn9e3sv4bzq4rqk4kzh (the team this Mac reports to)")
    }

    @Test func aRefusalExitsOneWithTheKey() {
        let explanation = ServiceError.managed(.allowShares, ManagedPolicy(shares: false)).explanation
        #expect(
            CommandLineRecovery.lines(for: explanation) == [
                "osmates: Your organization turned shared folders off on this Mac (managed key AllowShares).",
                "Ask your organization's administrator, who sets it in a configuration profile.",
            ])
        #expect(CommandLineRecovery.exitStatus(for: explanation.kind) == 1)
    }
}
