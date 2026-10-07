import Foundation
import OSMatesDomain
import Testing

extension IntegrationTests {
    @Suite struct GuestAgent {
        let environment = IntegrationEnvironment.current

        @Test(.timeLimit(.minutes(20)))
        func runsProgramsAndMovesFiles() async throws {
            let environment = try #require(environment)
            let name = "it-agent-\(UUID().uuidString.prefix(8).lowercased())"
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let machine = try decoder.decode(
                MachineConfiguration.self,
                from: Data(
                    environment.run(
                        environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates",
                        "--json"
                    ).utf8))
            let spec = machine.spec(in: MachineBundle(library: IntegrationTests.CloudImages.library, id: machine.id))
            defer {
                environment.stop(spec)
                _ = try? environment.run(environment.cli, "vm", "delete", name)
            }
            try environment.run(environment.cli, "vm", "start", name)

            // The first request waits while the guest boots and its agent starts.
            #expect(try environment.guestOutput(name, "uname", "-s") == "Linux")
            #expect(try environment.guestOutput(name, "id", "-un") == "root")
            #expect(
                try environment.exec(name, ["id", "-un"], options: ["--user", "osmates"]).standardOutput
                    == Data("osmates\n".utf8))
            #expect(try environment.guestOutput(name, "echo", "$HOME", "; true") == "$HOME ; true")

            let failed = try environment.exec(name, ["sh", "-c", "echo out; echo err >&2; exit 3"])
            #expect(failed.exitCode == 3)
            #expect(failed.standardOutput == Data("out\n".utf8) && failed.standardError == Data("err\n".utf8))

            let started = ContinuousClock.now
            let slow = try environment.exec(name, ["sh", "-c", "sleep 60"], options: ["--timeout", "1"])
            #expect(slow.timedOut && slow.signal == SIGKILL)
            #expect(ContinuousClock.now - started < .seconds(15))

            let flood = try environment.exec(name, ["head", "-c", "1000000", "/dev/zero"])
            #expect(flood.standardOutputTruncated && flood.standardOutput.count == GuestCommand.maximumOutputLimit)

            let local = environment.workDirectory.appending(path: "\(name).bin")
            let returned = environment.workDirectory.appending(path: "\(name).returned")
            defer {
                try? FileManager.default.removeItem(at: local)
                try? FileManager.default.removeItem(at: returned)
            }
            let contents = Data((0..<(3 << 20)).map { _ in UInt8.random(in: 0...255) })
            try contents.write(to: local)
            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: local.path)
            try environment.run(
                environment.cli, "vm", "copy", local.path, "\(name):/home/osmates/", "--owner", "osmates")
            #expect(
                try environment.guestOutput(name, "stat", "-c", "%U %a %s", "/home/osmates/\(local.lastPathComponent)")
                    == "osmates 640 \(contents.count)")
            try environment.run(
                environment.cli, "vm", "copy", "\(name):/home/osmates/\(local.lastPathComponent)", returned.path)
            #expect(try Data(contentsOf: returned) == contents)

            // A guest process that reaches the agent through the loopback transport must be refused.
            _ = try environment.guestOutput(name, "modprobe", "vsock_loopback")
            let probe = try environment.exec(
                name,
                [
                    "python3", "-c",
                    """
                    import json, socket, struct
                    s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
                    m = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "hello", "params": {"version": 1}}).encode()
                    try:
                        s.connect((1, 1023))
                        s.sendall(struct.pack(">I", len(m)) + m)
                        reply = s.recv(100)
                    except (ConnectionResetError, BrokenPipeError):
                        reply = b""
                    print(repr(reply))
                    """,
                ],
                options: ["--user", "osmates"])
            #expect(String(decoding: probe.standardOutput, as: UTF8.self) == "b''\n", "\(probe)")
        }
    }
}
