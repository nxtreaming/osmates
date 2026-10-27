import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesPlatform

// A signed build's `osmates` as osmatesd reads it (ADR-0077 point 2).
extension IntegrationTests {
    @Suite(.timeLimit(.minutes(1))) struct CodeIdentity {
        let environment = IntegrationEnvironment.current
        let processes = SystemProcessMonitor()

        @Test func namesABareBinaryByIdentifierAndOrganization() throws {
            let cli = try #require(environment).cli.path
            let identity = SystemCodeIdentity(processes: processes)

            let client = AgentClient(signature: try identity.signature(ofExecutable: cli))

            #expect(client.kind == .team && client.name == "CLI" && client.organization != nil)
        }
    }
}
