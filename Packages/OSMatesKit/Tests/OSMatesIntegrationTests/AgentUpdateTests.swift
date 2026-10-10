import Foundation
import OSMatesDomain
import Testing

// ADR-0040: the worker replaces an agent of any other build with the app's before the agent serves, here an agent of
// another protocol that `make agent-variant` builds, on Debian machines from the library.
extension IntegrationTests {
    @Suite(
        .serialized,
        .enabled(if: IntegrationEnvironment.agentVariants != nil, "Set OSMATES_AGENT_VARIANT; make integration does."))
    struct AgentUpdate {
        let environment = IntegrationEnvironment.current
        static let agent = "/usr/local/bin/osmates-agent"

        func machine(_ prefix: String, in environment: IntegrationEnvironment) throws -> String {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates")
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            return name
        }

        // Puts the variant where the agent is, as a person installing it by hand would, and runs `then` in the same
        // command. Restarting the agent ends the command's connection, so its answer may not come.
        func install(_ variant: URL, in machine: String, then: String, _ environment: IntegrationEnvironment) throws {
            try environment.run(environment.cli, "vm", "copy", variant.path, "\(machine):/tmp/osmates-agent-variant")
            let script =
                "install -m 0755 /tmp/osmates-agent-variant \(Self.agent).tmp && mv \(Self.agent).tmp \(Self.agent)"
                + (then.isEmpty ? "" : " && \(then)")
            _ = try? environment.exec(machine, ["sh", "-c", script])
        }

        func variant(in environment: IntegrationEnvironment) throws -> URL {
            try #require(IntegrationEnvironment.agentVariants).appending(path: "osmates-agent-linux-arm64")
        }

        @Test(.timeLimit(.minutes(10))) func updatesALinuxAgentOfAnotherProtocol() async throws {
            let environment = try #require(environment)
            let variant = try variant(in: environment)
            let name = try machine("it-update", in: environment)
            defer { environment.remove(name) }
            let (old, new) = (try environment.variant(variant, for: .linux), try environment.appAgent(for: .linux))

            try install(variant, in: name, then: "systemctl --no-block restart osmates-agent.service", environment)
            let restarted = ContinuousClock.now

            // A request waits while the worker replaces the agent, and the app's build serves it.
            #expect(try environment.guestOutput(name, "uname", "-s") == "Linux")
            let took = ContinuousClock.now - restarted
            #expect(took < .seconds(15), "the update took \(took)")
            #expect(
                try environment.showsUpdate(of: name, from: old, to: new),
                "\((try? environment.events(of: name)) ?? [])")
            let installed = try environment.guestOutput(name, "sha256sum", Self.agent)
            #expect(installed.hasPrefix(try environment.guestAgent(for: .linux).agentSHA256.hex))
            #expect(try environment.exec(name, ["test", "-e", "\(Self.agent).update"]).exitCode == 1)
            print("A Linux agent was updated in \(took).")
        }

        // At boot the old agent serves before cloud-init's per-boot script puts the seed's in place, so the worker and
        // the seed both replace it, with the same build.
        @Test(.timeLimit(.minutes(10))) func aRestartRacesTheSeedAndEndsWithTheAppsBuild() async throws {
            let environment = try #require(environment)
            let variant = try variant(in: environment)
            let name = try machine("it-seed", in: environment)
            defer { environment.remove(name) }

            try install(variant, in: name, then: "", environment)
            let variantDigest = try environment.run(URL(filePath: "/usr/bin/shasum"), "-a", "256", variant.path)
            try #require(try environment.guestOutput(name, "sha256sum", Self.agent).hasPrefix(variantDigest.prefix(64)))
            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.virtualMachines().first { $0.name == name }?.state == .stopped
                })
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")

            let new = try environment.appAgent(for: .linux)
            let events = try environment.events(of: name)
            #expect(events.last { $0.contains("guest agent") && $0.contains("connected") }?.contains(new) == true)
            #expect(!events.contains { $0.contains("could not be updated") }, "\(events)")
            let installed = try environment.guestOutput(name, "sha256sum", Self.agent)
            #expect(installed.hasPrefix(try environment.guestAgent(for: .linux).agentSHA256.hex))
        }

        // An agent that cannot be replaced serves nothing, and the machine's next start tries again.
        @Test(.timeLimit(.minutes(10))) func reportsALinuxUpdateThatFails() async throws {
            let environment = try #require(environment)
            let variant = try variant(in: environment)
            let name = try machine("it-refused", in: environment)
            defer { environment.remove(name) }

            try install(
                variant, in: name,
                then: "chattr +i \(Self.agent) && systemd-run --on-active=60 chattr -i \(Self.agent) "
                    + "&& systemctl --no-block restart osmates-agent.service", environment)
            let unlocked = ContinuousClock.now + .seconds(60)

            #expect(
                try await environment.eventually(timeout: .seconds(45)) {
                    try environment.events(of: name).contains {
                        $0.contains("could not be updated") && $0.contains("Operation not permitted")
                    }
                }, "\((try? environment.events(of: name)) ?? [])")
            #expect {
                try environment.exec(name, ["true"])
            } throws: { error in
                (error as? CommandFailure)?.output.contains("Operation not permitted") == true
            }

            try await Task.sleep(until: unlocked + .seconds(5))
            try environment.run(environment.cli, "vm", "stop", name)
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.virtualMachines().first { $0.name == name }?.state == .stopped
                })
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            let installed = try environment.guestOutput(name, "sha256sum", Self.agent)
            #expect(installed.hasPrefix(try environment.guestAgent(for: .linux).agentSHA256.hex))
        }
    }
}
