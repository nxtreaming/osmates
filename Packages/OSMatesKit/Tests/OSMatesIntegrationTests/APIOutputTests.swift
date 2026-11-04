import Foundation
import Testing

// The --json outputs no other suite reads, each validated strictly by `IntegrationEnvironment.finished` against the
// committed schemas (ADR-0130). One library machine, which the test makes, starts once and deletes.
extension IntegrationTests {
    @Suite(.serialized) struct APIOutputs {
        let environment = IntegrationEnvironment.current

        static func object(_ text: String) throws -> [String: Any] {
            try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }

        @Test(.timeLimit(.minutes(2))) func theHostsOutputs() throws {
            let environment = try #require(environment)
            for command in [
                ["status"], ["vm", "list"], ["vm", "images"], ["job", "list"], ["agents", "list"],
                ["audit", "machines"], ["mcp", "clients"], ["recordings", "list"], ["diagnostics", "--list"],
                ["remote", "status"], ["remote", "tokens"], ["remote", "connections"],
            ] {
                let ended = try IntegrationEnvironment.finished(environment.cli, command + ["--json"])
                #expect(ended.status == 0, "\(command): \(ended.errors)")
            }
        }

        // Remote's switch set as it was, and a token made and revoked at once (ADR-0150 point 6).
        @Test(.timeLimit(.minutes(2))) func remotesOutputs() throws {
            let environment = try #require(environment)
            let status = try Self.object(try environment.run(environment.cli, "remote", "status", "--json"))
            let local = (status["settings"] as? [String: Any])?["local"] as? Bool == true
            try environment.run(environment.cli, "remote", "set", "local", local ? "on" : "off", "--json")
            let name = "api-outputs-\(UUID().uuidString.prefix(6).lowercased())"
            let created = try Self.object(
                try environment.run(environment.cli, "remote", "token", "create", name, "--days", "1", "--json"))
            defer { _ = try? IntegrationEnvironment.run(environment.cli, ["remote", "token", "revoke", name]) }
            #expect((created["secret"] as? String)?.hasPrefix("osm_") == true)
            let tokens = try IntegrationEnvironment.finished(environment.cli, ["remote", "tokens", "--json"])
            #expect(tokens.status == 0 && !tokens.output.contains("osm_"))
        }

        @Test(.timeLimit(.minutes(20))) func aMachinesOutputs() throws {
            let environment = try #require(environment)
            let name = "api-outputs-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates", "--json")
            defer { environment.delete(name) }

            // `vm set --json` prints the machine's info whatever it changed, forwards alone included.
            for change in [["--cpus", "2"], ["--forward", "18431:80"], ["--unforward", "18431"]] {
                let info = try Self.object(
                    try IntegrationEnvironment.run(environment.cli, ["vm", "set", name] + change + ["--json"]))
                #expect(info["status"] != nil && info["configuration"] != nil, "\(change)")
            }
            // The disk alone grows quietly, then the info has the growth its guest makes at the next start.
            let grown = try Self.object(
                try IntegrationEnvironment.run(environment.cli, ["vm", "set", name, "--disk", "10G", "--json"]))
            let configuration = try #require(grown["configuration"] as? [String: Any], "\(grown)")
            #expect(configuration["diskSize"] as? Int == 10 << 30, "\(configuration)")
            #expect(configuration["partitionGrowth"] != nil, "\(configuration)")
            try environment.run(environment.cli, "vm", "info", name, "--json")
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "api-outputs", "--json")
            try environment.run(environment.cli, "snapshot", "list", name, "--json")
            try environment.run(
                environment.cli, "snapshot", "edit", name, "api-outputs", "--name", "api-outputs-2", "--json")
            try environment.run(environment.cli, "snapshot", "auto", name, "--keep", "4", "--json")

            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(600))
            defer { environment.stop(named: name) }
            // A running machine's info carries its worker's memory (ADR-0149).
            let running = try Self.object(try environment.run(environment.cli, "vm", "info", name, "--json"))
            #expect(running["memory"] != nil, "\(running)")
            let job = try Self.object(
                try environment.run(environment.cli, "vm", "exec", name, "--detach", "--json", "--", "sleep", "1"))
            let id = try #require(job["id"] as? String)
            try environment.run(environment.cli, "job", "status", id, "--wait", "--json", timeout: .seconds(120))
            let exec = try Self.object(try environment.run(environment.cli, "vm", "exec", name, "--json", "--", "true"))
            #expect(exec["exitCode"] as? Int == 0, "\(exec)")
        }
    }
}
