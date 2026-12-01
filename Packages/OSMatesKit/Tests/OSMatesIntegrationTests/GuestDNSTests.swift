import Foundation
import OSMatesDomain
import Testing

// A library Debian 13 machine resolves through its agent once the agent runs: systemd-resolved prefers the agent's
// loopback server for every name, which answers over UDP and TCP through the Mac's resolver, by the machine's policy
// (ADR-0015, amended). OSMATES_SPLIT_DNS_NAME names a name only the Mac's VPN resolves, and
// OSMATES_SPLIT_DNS_ADDRESS its IPv4 address, which the allowlist step needs in 10.99.0.0/24. Nothing sets them;
// without them that step is left out. One guest at a time.
extension IntegrationTests {
    @Suite(.serialized) struct GuestDNS {
        let environment = IntegrationEnvironment.current
        static let splitName = IntegrationEnvironment.setting("OSMATES_SPLIT_DNS_NAME")
        static let splitAddress = IntegrationEnvironment.setting("OSMATES_SPLIT_DNS_ADDRESS")
        static let dropIn = "/run/systemd/resolved.conf.d/osmates-agent.conf"

        func machine(_ prefix: String, _ options: [String], in environment: IntegrationEnvironment) throws -> String {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            print("Machine: \(name)")
            try IntegrationEnvironment.run(
                environment.cli,
                ["vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates"] + options)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            return name
        }

        func waitForTheAgentsServer(_ name: String, in environment: IntegrationEnvironment) async throws {
            let ready = try await environment.eventually(timeout: .seconds(60)) {
                let global = (try? environment.guestOutput(name, "resolvectl", "dns")) ?? ""
                return global.contains("Global: 127.79.83.53")
            }
            let state =
                ((try? environment.guestOutput(name, "/bin/sh", "-c", "cat \(Self.dropIn); resolvectl status")) ?? "-")
            #expect(ready, "resolved's global server is the agent's: \(state.prefix(3000))")
        }

        // A query straight to the agent's server, over UDP or TCP: its RCODE and its answers' count.
        static func ask(_ name: String, tcp: Bool) -> String {
            """
            import socket, struct
            q = struct.pack(">HHHHHH", 0x4242, 0x0100, 1, 0, 0, 0)
            q += b"".join(bytes([len(p)]) + p.encode() for p in "\(name)".split(".")) + b"\\0" + struct.pack(">HH", 1, 1)
            if \(tcp ? "True" : "False"):
                s = socket.create_connection(("127.79.83.53", 53), timeout=10)
                s.sendall(struct.pack(">H", len(q)) + q)
                size = struct.unpack(">H", s.recv(2))[0]
                r = b""
                while len(r) < size:
                    r += s.recv(size - len(r))
            else:
                s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
                s.settimeout(10)
                s.sendto(q, ("127.79.83.53", 53))
                r, _ = s.recvfrom(4096)
            flags, qd, an = struct.unpack(">HHH", r[2:8])
            print(struct.unpack(">H", r[:2])[0] == 0x4242, flags & 15, an)
            """
        }

        @Test(.timeLimit(.minutes(20))) func anOpenMachineResolvesThroughTheMac() async throws {
            let environment = try #require(environment)
            let name = try machine("dns-open", [], in: environment)
            defer { environment.remove(name) }
            try await waitForTheAgentsServer(name, in: environment)
            let dropIn = try environment.guestOutput(name, "cat", Self.dropIn)
            #expect(dropIn.contains("DNS=127.79.83.53") && dropIn.contains("Domains=~."), "\(dropIn)")
            #expect(try environment.exec(name, ["getent", "ahostsv4", "example.com"]).exitCode == 0)
            for tcp in [false, true] {
                let answer = try environment.guestOutput(name, "python3", "-c", Self.ask("example.com", tcp: tcp))
                #expect(answer.hasPrefix("True 0"), "tcp \(tcp): \(answer)")
            }
            let worker = try environment.run(environment.cli, "vm", "logs", name, "--source", "worker")
            #expect(worker.contains("forwards the guest's DNS to the Mac"), "\(worker.suffix(2000))")
            if let split = Self.splitName {
                let answer = try environment.guestOutput(name, "getent", "ahostsv4", split)
                #expect(answer.hasPrefix(Self.splitAddress ?? "-"), "\(split): \(answer)")
            } else {
                print("No OSMATES_SPLIT_DNS_NAME: the VPN's name is not checked.")
            }
            // After a restart of the agent, its drop-in stays and DNS comes back with the new connection. The restart
            // does not block, as it ends the agent's cgroup and the exec with it.
            let unit = ["systemctl", "show", "-p", "InvocationID", "--value", "osmates-agent.service"]
            let before = try environment.guestOutput(name, unit)
            _ = try? environment.exec(name, ["systemctl", "--no-block", "restart", "osmates-agent.service"])
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    ((try? environment.guestOutput(name, unit)) ?? before) != before
                }, "the agent restarted")
            try await waitForTheAgentsServer(name, in: environment)
            #expect(try environment.exec(name, ["getent", "ahostsv4", "example.com"]).exitCode == 0)
        }

        // The filter's DNS rules hold for queries through the agent: a name the list names resolves, another is
        // NXDOMAIN, and the VPN's name only when the list names it.
        @Test(.timeLimit(.minutes(20))) func anAllowlistMachineKeepsTheFiltersRules() async throws {
            let environment = try #require(environment)
            var options = ["--egress", "allowlist", "--allow", "example.com"]
            if let split = Self.splitName {
                options += ["--allow", split, "--allow", "10.99.0.0/24"]
            }
            let name = try machine("dns-allow", options, in: environment)
            defer { environment.remove(name) }
            try await waitForTheAgentsServer(name, in: environment)
            #expect(try environment.exec(name, ["getent", "ahostsv4", "example.com"]).exitCode == 0)
            #expect(try environment.exec(name, ["getent", "ahostsv4", "example.org"]).exitCode != 0)
            #expect(
                try environment.guestOutput(name, "python3", "-c", Self.ask("example.org", tcp: false)) == "True 3 0")
            #expect(
                try environment.exec(
                    name, ["curl", "-sS", "-o", "/dev/null", "--max-time", "10", "https://example.com"]
                ).exitCode == 0)
            if let split = Self.splitName {
                let answer = try environment.guestOutput(name, "getent", "ahostsv4", split)
                #expect(answer.hasPrefix(Self.splitAddress ?? "-"), "\(split): \(answer)")
            }
            let log = try environment.run(environment.cli, "vm", "logs", name, "--source", "egress")
            #expect(log.contains("example.org") && log.contains("no_rule"), "\(log.suffix(2000))")
        }
    }
}
