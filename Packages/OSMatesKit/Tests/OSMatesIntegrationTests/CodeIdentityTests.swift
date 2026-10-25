import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesPlatform

// A signed build's `osmates` as osmatesd reads it: the only program that opens an agent's session (ADR-0077 point 2).
extension IntegrationTests {
    @Suite(.timeLimit(.minutes(1))) struct CodeIdentity {
        let environment = IntegrationEnvironment.current
        let processes = SystemProcessMonitor()

        @Test func namesABareBinaryByIdentifierAndOrganization() throws {
            let cli = try #require(environment).cli.path
            let identity = SystemCodeIdentity(processes: processes, commandLineIdentifier: "com.osmates.OSMates.CLI")

            let client = AgentClient(signature: try identity.signature(ofExecutable: cli))

            #expect(client.kind == .team && client.name == "CLI" && client.organization != nil)
        }

        // Started suspended so that it does nothing; the test runner, signed ad hoc, does not satisfy it.
        @Test func theCommandLineToolSatisfiesItsRequirement() throws {
            let cli = try #require(environment).cli.path
            let reader = SystemCodeIdentity(processes: processes, commandLineIdentifier: "com.osmates.OSMates.CLI")
            let team = try #require(try reader.signature(ofExecutable: cli).teamIdentifier)
            let built = SystemCodeIdentity(
                processes: processes, commandLineIdentifier: "com.osmates.OSMates.CLI", team: team)
            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_START_SUSPENDED))
            let argv = [strdup(cli), strdup("--version"), nil]
            defer {
                for argument in argv {
                    free(argument)
                }
            }
            let variables: [UnsafeMutablePointer<CChar>?] = [nil]
            var pid: pid_t = 0
            try #require(posix_spawn(&pid, cli, nil, &attributes, argv, variables) == 0)
            defer {
                kill(pid, SIGKILL)
                waitpid(pid, nil, 0)
            }

            #expect(built.isCommandLineTool(try #require(processes.owner(pid))))
            #expect(!built.isCommandLineTool(try #require(processes.owner(getpid()))))
        }
    }
}
