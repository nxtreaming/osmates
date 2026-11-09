import Foundation
import OSMatesDomain
import Testing

// Programs OSMates starts get each active grant's placeholder under its variable and Node's authority file; their own
// variables stay (ADR-0160 point 4).
@Suite struct CredentialEnvironmentTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let gh = CredentialID()
    static let npm = CredentialID()
    static let bare = CredentialID()
    static let variables = [gh: "GH_TOKEN", npm: "NPM_TOKEN"]

    static func grant(_ credential: CredentialID, ending end: Date? = nil, ended: Bool = false) -> CredentialGrant {
        CredentialGrant(
            credential: credential, grantedAt: now.addingTimeInterval(-60), expiry: end.map { .at($0) } ?? .never,
            ended: ended ? CredentialGrantEnd(at: now, reason: .machineStopped) : nil)
    }

    @Test func activeGrantsGivePlaceholdersAndTheAuthorityFile() {
        let gh = Self.grant(Self.gh)
        let bare = Self.grant(Self.bare)
        let environment = CredentialEnvironment.adding(
            [gh, bare], variables: Self.variables, for: .linux, to: ["LANG": "C"], at: Self.now)
        #expect(
            environment == [
                "LANG": "C", "GH_TOKEN": gh.placeholder, "NODE_EXTRA_CA_CERTS": "/etc/osmates/authority.pem",
            ])
        let windows = CredentialEnvironment.adding(
            [gh], variables: Self.variables, for: .windows, to: [:], at: Self.now)
        #expect(windows["NODE_EXTRA_CA_CERTS"] == #"C:\ProgramData\OSMates\authority.pem"#)
        let mac = CredentialEnvironment.adding([gh], variables: Self.variables, for: .macOS, to: [:], at: Self.now)
        #expect(mac["NODE_EXTRA_CA_CERTS"] == "/Library/Application Support/OSMates/authority.pem")
    }

    @Test func endedGrantsGiveNothing() {
        let grants = [
            Self.grant(Self.gh, ending: Self.now), Self.grant(Self.npm, ended: true),
        ]
        let environment = CredentialEnvironment.adding(
            grants, variables: Self.variables, for: .linux, to: ["LANG": "C"], at: Self.now)
        #expect(environment == ["LANG": "C"])
    }

    @Test func theRequestsOwnVariablesStay() {
        let gh = Self.grant(Self.gh)
        let npm = Self.grant(Self.npm)
        let own = ["GH_TOKEN": "mine", "node_extra_ca_certs": "/tmp/ca.pem", "npm_token": "theirs"]
        let linux = CredentialEnvironment.adding(
            [gh, npm], variables: Self.variables, for: .linux, to: own, at: Self.now)
        #expect(linux["GH_TOKEN"] == "mine" && linux["NPM_TOKEN"] == npm.placeholder)
        #expect(linux["NODE_EXTRA_CA_CERTS"] == "/etc/osmates/authority.pem")
        // Windows has one variable whatever its case.
        let windows = CredentialEnvironment.adding(
            [gh, npm], variables: Self.variables, for: .windows, to: own, at: Self.now)
        #expect(windows == own)
    }
}
