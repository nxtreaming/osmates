import Foundation
import OSMatesAPI
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0130 points 4 and 5, ADR-0150 point 6.
@Suite(.timeLimit(.minutes(1))) struct RemoteCommandOutputTests {
    static let repository = ReferenceVocabulary.repository(of: #filePath)

    let remote: RemoteSessions

    init() {
        let library = MachineLibrary.fake(store: FakeMachineStore())
        let access = AgentAccess(
            store: FakePermissionStore(), identities: FakeCodeIdentity(), processes: FakeProcessMonitor(),
            presenter: FakeApprovalPresenter(), files: FakeHostFileSystem(), library: library,
            commandLineIdentifier: FakeCodeIdentity.commandLineIdentifier)
        remote = RemoteSessions(store: FakeRemoteStore(), access: access, launcher: FakeRemoteHelperLauncher())
    }

    // The bytes the command prints, against its schema under docs/reference/schemas/0/cli/remote.
    static func check<Output: Codable>(_ output: Output, _ command: String) throws {
        let printed = try CommandLineJSON.document(output)
        let file = repository.appending(path: "docs/reference/schemas/0/cli/remote/\(command).json")
        for validator in [
            try SchemaValidator(try TypeSchema.document(for: Output.self, context: .commandLine)),
            try SchemaValidator(file: file),
        ] {
            let violations = try validator.violations(of: printed, mode: .strict)
            #expect(violations.isEmpty, "remote \(command): \(violations)")
        }
    }

    @Test func everyOutputMeetsItsCommandsSchema() async throws {
        try Self.check(try await remote.remoteStatus(), "status")
        try Self.check(try await remote.remoteTokens(), "tokens")
        try Self.check(try await remote.remoteConnections(), "connections")
        try Self.check(try await remote.setRemoteSettings(RemoteSettings(local: true)), "set")

        let ci = try await remote.createRemoteToken(RemoteTokenRequest(name: "ci", profile: .readOnly, days: 30))
        let mine = try await remote.createRemoteToken(RemoteTokenRequest(name: "my “script” ✓"))
        try Self.check(ci, "token/create")
        try Self.check(mine, "token/create")

        _ = try await remote.open(
            RemoteAgentHello(
                token: RemoteTokenDigest(of: ci.secret), era: .modern, address: "127.0.0.1:52144",
                reportedName: HostileGuest.hostile))
        _ = try await remote.open(
            RemoteAgentHello(token: RemoteTokenDigest(of: mine.secret), era: .legacy, address: "127.0.0.1:52145"))
        let connections = try await remote.remoteConnections()
        #expect(connections.map(\.era) == [.modern, .legacy] && connections.first?.reportedName != nil)
        try Self.check(connections, "connections")
        let tokens = try await remote.remoteTokens()
        #expect(tokens.count == 2 && tokens.allSatisfy { $0.lastUsedAt != nil })
        try Self.check(tokens, "tokens")
        try Self.check(try await remote.remoteStatus(), "status")
        try Self.check(try await remote.setRemoteSettings(RemoteSettings(local: false)), "set")
    }
}
