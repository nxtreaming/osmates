import Darwin
import Foundation
import OSMatesDomain
import Testing

// DV-01 on the engine: TCP and UDP from the Mac's 127.0.0.1 and ::1 to services on Windows' loopback, through the agent
// on its serial port, added from the CLI and removed through MCP, whatever Windows' firewall says (ADR-0084).
extension IntegrationTests.Windows {
    // Echo servers of .NET in the agent's LocalSystem: TCP on 127.0.0.1:8000 and [::1]:8001, UDP on 127.0.0.1:5300.
    // Add-Type fails on a warning too and C# 5 has no discard, so the echo task goes to a local (CS4014).
    static let echoServers = """
        $ErrorActionPreference = 'Stop'
        Add-Type -TypeDefinition @'
        using System; using System.Net; using System.Net.Sockets; using System.Threading.Tasks;
        public static class OSMatesEcho {
            public static void Tcp(IPAddress address, int port) {
                var listener = new TcpListener(address, port);
                listener.Start();
                Task.Run(async () => {
                    while (true) {
                        var client = await listener.AcceptTcpClientAsync();
                        var echo = Task.Run(async () => {
                            using (client) {
                                var stream = client.GetStream();
                                var buffer = new byte[65536];
                                int count;
                                while ((count = await stream.ReadAsync(buffer, 0, buffer.Length)) > 0)
                                    await stream.WriteAsync(buffer, 0, count);
                                client.Client.Shutdown(SocketShutdown.Send);
                            }
                        });
                    }
                });
            }
            public static void Udp(IPAddress address, int port) {
                var udp = new UdpClient(new IPEndPoint(address, port));
                Task.Run(async () => {
                    while (true) {
                        var received = await udp.ReceiveAsync();
                        await udp.SendAsync(received.Buffer, received.Buffer.Length, received.RemoteEndPoint);
                    }
                });
            }
        }
        '@
        """

    static let echoes =
        echoServers + """

            [OSMatesEcho]::Tcp([Net.IPAddress]::Loopback, 8000)
            [OSMatesEcho]::Tcp([Net.IPAddress]::IPv6Loopback, 8001)
            [OSMatesEcho]::Udp([Net.IPAddress]::Loopback, 5300)
            while ($true) { Start-Sleep -Seconds 60 }
            """

    func checksForwards(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        // Compiled here first: the process below has nobody to tell the compiler's words to.
        _ = try environment.guestOutput(name, GuestCommand.powerShell(Self.echoServers))
        _ = try startsAProcess(Self.echoes, in: name, environment)
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                try environment.guestOutput(
                    name, "powershell.exe", "-NoProfile", "-Command",
                    "@(Get-NetTCPConnection -State Listen -LocalPort 8000,8001 -ErrorAction SilentlyContinue).Count"
                ) == "2"
            }, "the echo servers listen")
        let forwards = [
            "18000:8000", "18001:[::1]:8001", "18007:8001", "18008:7999", "15300:5300/udp", "15302:5399/udp",
        ]
        try IntegrationEnvironment.run(environment.cli, ["vm", "set", name] + forwards.flatMap { ["--forward", $0] })
        // 18000 goes alone: MCP removes it below, and a request naming a missing forward changes nothing.
        defer {
            _ = try? IntegrationEnvironment.run(
                environment.cli,
                ["vm", "set", name]
                    + ["18001", "18007", "18008", "15300/udp", "15302/udp"].flatMap { ["--unforward", $0] })
            _ = try? IntegrationEnvironment.run(environment.cli, ["vm", "set", name, "--unforward", "18000"])
        }

        let file = environment.workDirectory.appending(path: "\(name)-forward.bin")
        try IntegrationEnvironment.run(
            URL(filePath: "/bin/sh"), ["-c", "head -c 268435456 /dev/urandom > \"$1\"", "sh", file.path])
        defer { try? FileManager.default.removeItem(at: file) }
        let expected = try IntegrationEnvironment.run(
            URL(filePath: "/bin/sh"), ["-c", "shasum -a 256 < \"$1\"", "sh", file.path]
        ).prefix(64).description
        let echoed = try LoopbackClient("127.0.0.1", port: 18000, timeout: 120).echo(file)
        #expect(echoed.sha256 == expected && echoed.bytes == 256 << 20)
        let seconds = Double(echoed.took.components.seconds) + Double(echoed.took.components.attoseconds) / 1e18
        print(
            String(
                format: "256 MiB went through Windows' forward and back in %.1f s, %.1f MB/s each way.", seconds,
                Double(256 << 20) / seconds / 1e6))
        var generator = SystemRandomNumberGenerator()
        let sixteen = Data(
            (0..<(16 << 20) / 8).flatMap { _ in withUnsafeBytes(of: generator.next() as UInt64, Array.init) })
        #expect(try LoopbackClient("::1", port: 18000).echo(sixteen) == sixteen)
        #expect(try LoopbackClient("::1", port: 18001).echo(sixteen) == sixteen)

        // localhost is 127.0.0.1 and then ::1, where Windows refuses at once only without its SYN sent again.
        let started = ContinuousClock.now
        #expect(try LoopbackClient("127.0.0.1", port: 18007).echo(Data("v6".utf8)) == Data("v6".utf8))
        let took = ContinuousClock.now - started
        #expect(took < .seconds(1), "a service on ::1 alone answered after \(took)")
        // How the Mac's read ended tells the host's side from the agent's: 0 is the end (FIN), ECONNRESET (54) the
        // reset a refusal sends, EAGAIN (35) the client's timeout with neither. Ten connections: a stream released
        // before its reset ran ended with the end three times in four (FX-75).
        var endings: [Int32] = []
        var slowest = Duration.zero
        for _ in 0..<10 {
            let refusing = ContinuousClock.now
            endings.append(try LoopbackClient("127.0.0.1", port: 18008).ending())
            slowest = max(slowest, ContinuousClock.now - refusing)
        }
        print(
            "Mac port 18008 to a closed guest port, ten connections: the reads ended with \(endings), "
                + "the slowest after \(slowest)")
        #expect(endings.allSatisfy { $0 == ECONNRESET }, "\(endings)")
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                try environment.run(environment.cli, "vm", "events", name).contains(
                    "a connection to Mac port 18008 (tcp) was refused: nothing listens on localhost:7999 in the guest")
            }, "a closed port on both loopback addresses is a refusal")

        for source in ["127.0.0.1", "::1"] {
            let peer = try LoopbackClient(source, port: 15300, type: SOCK_DGRAM, timeout: 10)
            for length in [1, 512, 1400, 9000] {
                let datagram = Data(repeating: UInt8(length & 0xFF), count: length)
                try peer.sendDatagram(datagram)
                #expect(try peer.receiveDatagram() == datagram, "\(source) \(length)")
            }
        }
        // Windows answers a closed UDP port with WSAECONNRESET, which the agent maps to a refusal.
        let closed = try LoopbackClient("127.0.0.1", port: 15302, type: SOCK_DGRAM, timeout: 5)
        try closed.sendDatagram(Data("anyone".utf8))
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                try environment.run(environment.cli, "vm", "events", name).contains(
                    "a connection to Mac port 15302 (udp) was refused")
            })

        // Removed through MCP: new connections are refused on both addresses.
        let session = try MCPSession(environment: environment, machine: name)
        defer { session.close() }
        _ = try session.call("vm_forward", ["vm": name, "remove": ["18000"]])
        #expect(LoopbackClient.refuses("127.0.0.1", port: 18000) && LoopbackClient.refuses("::1", port: 18000))

        let privileged = environment.failure(["vm", "set", name, "--forward", "80"])
        #expect(privileged?.contains("macOS lets only root bind ports below 1024") == true, "\(privileged ?? "")")

        let workers = environment.workers(of: try run.configuration().id)
        try #require(!workers.isEmpty, "pgrep finds the machine's worker")
        let addresses = try Listening.addresses(of: workers)
        for listened in ["127.0.0.1:18001", "[::1]:18001", "127.0.0.1:15300", "[::1]:15300"] {
            #expect(addresses.contains(listened), "lsof lists \(listened) among \(addresses)")
        }
        // The egress filter's divert listener binds the gateway, not loopback (ADR-0086).
        let forwarded: Set<String> = ["18001", "18007", "18008", "15300", "15302"]
        let (forwardListeners, others) = addresses.reduce(into: ([String](), [String]())) { split, address in
            if forwarded.contains(String(address.split(separator: ":").last ?? "")) {
                split.0.append(address)
            } else {
                split.1.append(address)
            }
        }
        #expect(forwardListeners.allSatisfy(Listening.isLoopback), "the forwards listen on \(forwardListeners)")
        let gateway = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "(Get-NetRoute -DestinationPrefix '0.0.0.0/0' | Select-Object -First 1).NextHop")
        let bridge = MacServices.addresses(onBridgeHolding: gateway)
        let host = { (listened: String) in
            String(listened[..<(listened.lastIndex(of: ":") ?? listened.endIndex)]).trimmingCharacters(
                in: CharacterSet(charactersIn: "[]"))
        }
        #expect(
            !bridge.isEmpty && others.allSatisfy { bridge.contains(host($0)) },
            "the worker listens elsewhere only on the bridge of \(gateway), \(bridge): \(others)")
        // The guest's firewall never sees these connections: they start inside the guest, from the agent.
        let profile = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command", "(Get-NetConnectionProfile).NetworkCategory")
        print("Forwards worked with Windows counting OSMates' network as \(profile).")
    }
}
