import Darwin
import Foundation
import OSMatesDomain
import Testing

// MG-01's macOS machines have the agent; one with Remote Login, named by OSMATES_MACOS_MACHINE, is reached through a
// forward of its port 22, and a UDP datagram reaches nc in the guest (ADR-0084). Optional for DV-01's criterion. It
// uses Mac ports 12222 and 15310.
extension IntegrationTests {
    @Suite(
        .enabled(
            if: IntegrationEnvironment.setting("OSMATES_MACOS_MACHINE") != nil,
            "Set OSMATES_MACOS_MACHINE to a macOS machine with Remote Login."))
    struct MacOSForwards {
        let environment = IntegrationEnvironment.current

        // One guest at a time: a machine the test started stops again before the next suite starts one.
        @Test(.timeLimit(.minutes(10))) func forwardsToTheGuest() async throws {
            let environment = try #require(environment)
            let name = try #require(IntegrationEnvironment.setting("OSMATES_MACOS_MACHINE"))
            let starts = try environment.info(of: name).status.state != .running
            if starts {
                try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            }
            do {
                try await Self.forwards(to: name, environment)
            } catch {
                if starts {
                    try? await environment.stopsAndWaits(name)
                }
                throw error
            }
            if starts {
                try await environment.stopsAndWaits(name)
            }
        }

        // The macOS suite's chain checks the same once its sshd runs (ADR-0112).
        static func forwards(to name: String, _ environment: IntegrationEnvironment) async throws {
            try environment.run(
                environment.cli, "vm", "set", name, "--forward", "12222:22", "--forward", "15310:5310/udp")
            defer {
                _ = try? environment.run(
                    environment.cli, "vm", "set", name, "--unforward", "12222", "--unforward", "15310/udp")
            }

            for address in ["127.0.0.1", "::1"] {
                let banner = try LoopbackClient(address, port: 12222).receive()
                #expect(banner.map { String(decoding: $0, as: UTF8.self) }?.hasPrefix("SSH-2.0-") == true, "\(address)")
            }
            try environment.run(
                environment.cli, "vm", "exec", "--detach", name, "--", "/bin/sh", "-c",
                "rm -f /tmp/osmates-udp; nc -u -l 127.0.0.1 5310 > /tmp/osmates-udp")
            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    try environment.guestOutput(name, "/bin/sh", "-c", "lsof -nP -iUDP:5310 || true").contains("5310")
                }, "nc listens")
            let peer = try LoopbackClient("127.0.0.1", port: 15310, type: SOCK_DGRAM, timeout: 5)
            try peer.sendDatagram(Data("osmates".utf8))
            #expect(
                try await environment.eventually(timeout: .seconds(20)) {
                    try environment.guestOutput(name, "cat", "/tmp/osmates-udp") == "osmates"
                })
        }
    }
}
