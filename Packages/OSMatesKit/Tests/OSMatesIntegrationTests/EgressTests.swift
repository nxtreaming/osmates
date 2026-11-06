import Foundation
import OSMatesDomain
import OSMatesStorage
import Testing

// SF-05: an allowlist machine reaches only its destinations, DNS refuses the rest without leaving the Mac, a running
// Virtualization.framework machine's network goes off for an allowlist until OSMates restarts it, and the log outlives
// the machine (ADR-0086). One guest at a time, deleted once its test ends: library Debian 13 machines on
// Virtualization.framework, and Ubuntu 26.04 on the engine, whose probes report on the serial console.
extension IntegrationTests {
    @Suite(.serialized) struct Egress {
        let environment = IntegrationEnvironment.current

        // A range rule reaches Cloudflare's 1.1.1.1 by address; 1.0.0.1, outside it, is refused.
        static let rangeRule = "tcp 1.1.1.0/24:443"
        // A public name whose answer is a private address, which the allowlist names and the filter strips.
        static let rebindingName = "10.0.0.1.nip.io"

        // `network` is nat or shared:<name>, set before the first start.
        func machine(
            _ prefix: String, _ options: [String] = [], network: String = "nat", in environment: IntegrationEnvironment
        ) throws -> String {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try IntegrationEnvironment.run(
                environment.cli,
                ["vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates"] + options)
            if network != "nat" {
                try environment.run(environment.cli, "vm", "set", name, "--network", network)
            }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            return name
        }

        func egress(_ name: String, in environment: IntegrationEnvironment, _ options: String...) throws
            -> EgressStatus
        {
            let output = try IntegrationEnvironment.run(environment.cli, ["vm", "egress", name, "--json"] + options)
            return try JSONDecoder().decode(EgressStatus.self, from: Data(output.utf8))
        }

        // `vm restart` stops the machine and starts it again; its agent answers some seconds later.
        func restart(_ name: String, in environment: IntegrationEnvironment) async throws {
            try environment.run(environment.cli, "vm", "restart", name)
            #expect(
                try await environment.eventually(timeout: .seconds(180)) {
                    (try? environment.guestOutput(name, "echo", "ok")) == "ok"
                }, "\(name)'s agent answers after the restart")
        }

        // curl's exit status: 0 for an answer, 6 for a name it could not resolve, 7 or 56 for a refused connection.
        func curl(_ url: String, in machine: String, _ environment: IntegrationEnvironment, _ options: [String] = [])
            throws -> Int32?
        {
            try environment.exec(machine, ["curl", "-sS", "-o", "/dev/null", "--max-time", "10"] + options + [url])
                .exitCode
        }

        // What the filter, the machine and its run said, for a check that failed.
        func evidence(of machine: String, _ environment: IntegrationEnvironment) -> String {
            let read = { (arguments: [String]) in
                ((try? IntegrationEnvironment.run(environment.cli, arguments)) ?? "-").suffix(1500)
            }
            return "egress log: \(read(["vm", "logs", machine, "--source", "egress"]))\nevents: "
                + "\(read(["vm", "events", machine]))\ninfo: \(read(["vm", "info", machine]))"
        }

        // The guest's carrier on its one interface, read through its agent, which needs no network.
        func carrier(of machine: String, _ environment: IntegrationEnvironment) throws -> String {
            try environment.guestOutput(
                machine, "/bin/sh", "-c", "cat /sys/class/net/$(ls /sys/class/net | grep -v lo | head -1)/carrier")
        }

        func gateway(of machine: String, _ environment: IntegrationEnvironment) throws -> String {
            try environment.guestOutput(machine, "/bin/sh", "-c", "ip route | awk '/default/ {print $3}'")
        }

        // Read on the Mac: macOS gives the bridge a ULA of its own, which no rule of the prefix tells.
        func macULA(of machine: String, _ environment: IntegrationEnvironment) async throws -> String {
            try await MacServices.ula(ofBridgeHolding: try gateway(of: machine, environment))
        }

        // A query with EDNS for a name the policy refuses: NXDOMAIN with EDE 15 and no SOA, answered by the filter.
        static let refusedQuery = """
            import socket, struct
            q = struct.pack(">HHHHHH", 0x1234, 0x0100, 1, 0, 0, 1)
            q += b"".join(bytes([len(p)]) + p.encode() for p in "example.org".split(".")) + b"\\0" + struct.pack(">HH", 1, 1)
            q += b"\\0" + struct.pack(">HHIH", 41, 1232, 0, 0)
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.settimeout(3)
            s.sendto(q, ("1.1.1.1", 53))
            r, _ = s.recvfrom(4096)
            flags, qd, an, ns, ar = struct.unpack(">HHHHH", r[2:12])
            print(flags & 15, ns, b"\\x00\\x0f\\x00\\x02\\x00\\x0f" in r)
            """

        // Two requests on one port-80 connection, the second for another name: the relay resets it.
        static let secondHost = """
            import socket
            s = socket.create_connection(("example.com", 80), timeout=10)
            s.sendall(b"GET / HTTP/1.1\\r\\nHost: example.com\\r\\n\\r\\nGET / HTTP/1.1\\r\\nHost: example.org\\r\\n\\r\\n")
            data = b""
            try:
                while True:
                    chunk = s.recv(65536)
                    if not chunk:
                        break
                    data += chunk
                print("closed", data.count(b"HTTP/1.1 "))
            except ConnectionResetError:
                print("reset", data.count(b"HTTP/1.1 "))
            """

        // One name, one range and one port of the Mac: each is reached and nothing else, every refusal is logged, and
        // an allowed name that answers a private address gets no address (ADR-0086 decisions 7 and 9).
        @Test(.timeLimit(.minutes(30))) func allowsOnlyListedDestinations() async throws {
            let environment = try #require(environment)
            let server = try ByteServer(size: 1 << 20, ipv6: true)
            defer { server.stop() }
            let name = try machine(
                "egress-allow",
                [
                    "--egress", "allowlist", "--allow", "example.com", "--allow", Self.rangeRule, "--allow",
                    "tcp host:\(server.port)", "--allow", Self.rebindingName,
                ],
                in: environment)
            defer { environment.remove(name) }
            let status = try egress(name, in: environment)
            #expect(status.run == .filtered)
            #expect(try curl("https://example.com", in: name, environment) == 0)
            #expect(try curl("https://example.org", in: name, environment) == 6)
            let answer = try environment.guestOutput(name, "python3", "-c", Self.refusedQuery)
            #expect(answer == "3 0 True", "NXDOMAIN, no SOA, EDE 15: \(answer)")
            let range = try curl("https://1.1.1.1", in: name, environment)
            if range != 0 {
                // Which side ended the handshake: curl's account of it beside the filter's lines.
                let verbose = try environment.exec(
                    name, ["curl", "-v", "-o", "/dev/null", "--max-time", "10", "https://1.1.1.1"])
                print("SF-05 range: \(String(decoding: verbose.standardError, as: UTF8.self).suffix(3000))")
            }
            #expect(range == 0, "through the range rule: \(evidence(of: name, environment))")
            let started = ContinuousClock.now
            #expect(try curl("https://1.0.0.1", in: name, environment) != 0)
            #expect(ContinuousClock.now - started < .seconds(2), "refused fast")

            // DNS rebinding: the name is allowed, its private answer is not.
            let rebound = try environment.exec(name, ["getent", "ahostsv4", Self.rebindingName])
            #expect(rebound.exitCode != 0, "no address: \(rebound)")
            #expect(try curl("http://\(Self.rebindingName)/", in: name, environment) == 6)

            // A hello for another name on example.com's address is reset at once (ADR-0086 decision 11).
            let address = try environment.guestOutput(
                name, "/bin/sh", "-c", "getent ahostsv4 example.com | awk '{print $1; exit}'")
            let sent = ContinuousClock.now
            #expect(
                try curl("https://example.org", in: name, environment, ["--resolve", "example.org:443:\(address)"]) != 0
            )
            #expect(ContinuousClock.now - sent < .seconds(1), "a wrong server name is reset within a second")
            let pipelined = try environment.guestOutput(name, "python3", "-c", Self.secondHost)
            #expect(pipelined.hasPrefix("reset"), "a second Host on one connection: \(pipelined)")

            // The Mac's ULA over IPv6 through a host rule; the Internet over a manual IPv6 route is refused.
            let ula = try await macULA(of: name, environment)
            #expect(try curl("http://[\(ula)]:\(server.port)/", in: name, environment, ["-g"]) == 0, "\(ula)")
            let interface = try environment.guestOutput(
                name, "/bin/sh", "-c", "ip route | awk '/default/ {print $5}'")
            _ = try environment.exec(name, ["ip", "-6", "route", "replace", "default", "via", ula, "dev", interface])
            let routed = ContinuousClock.now
            #expect(try curl("http://[2606:4700:4700::1111]/", in: name, environment, ["-g"]) != 0)
            #expect(ContinuousClock.now - routed < .seconds(2), "refused over the manual route, not timed out")

            let log = try environment.run(environment.cli, "vm", "logs", name, "--source", "egress")
            #expect(
                log.contains("(rule)") && log.contains("no_rule") && log.contains("name_mismatch"),
                "\(log.suffix(2000))")
            #expect(log.contains("1.0.0.1:443"), "the refused connection has its line")
            #expect(log.contains("\(Self.rebindingName) A refused (rebinding) 10.0.0.1"), "\(log.suffix(2000))")
            let events = try environment.run(environment.cli, "vm", "events", name)
            #expect(events.contains("refused"))
        }

        @Test(.timeLimit(.minutes(30))) func dropsFramesToAnotherMAC() async throws {
            let environment = try #require(environment)
            let name = try machine(
                "egress-mac", ["--egress", "allowlist", "--allow", "example.com"], in: environment)
            defer { environment.remove(name) }
            let gateway = try gateway(of: name, environment)
            let interface = try environment.guestOutput(name, "/bin/sh", "-c", "ip route | awk '/default/ {print $5}'")
            _ = try environment.guestOutput(
                name, "ip", "neigh", "replace", gateway, "lladdr", "02:00:00:00:00:01", "nud", "permanent", "dev",
                interface)
            #expect(try curl("https://example.com", in: name, environment, ["-4"]) != 0)
            _ = try environment.guestOutput(name, "ip", "neigh", "del", gateway, "dev", interface)
            #expect(try curl("https://example.com", in: name, environment, ["-4"]) == 0)
            #expect(try environment.run(environment.cli, "vm", "logs", name, "--source", "egress").contains("link"))
        }

        // Open to Allowed Destinations Only takes the direct run's network off within 2 s, and it stays off through
        // the join after the Mac wakes and after osmatesd restarts, until OSMates restarts the machine (ADR-0086
        // decision 4). On NAT and on a shared network, which osmatesd makes again after its restart.
        @Test(.timeLimit(.minutes(30)), arguments: ["nat", "shared:egress-paths"])
        func switchesPathsOnVirtualization(network: String) async throws {
            let environment = try #require(environment)
            let name = try machine("egress-path", network: network, in: environment)
            defer { environment.remove(name) }
            let id = try environment.info(of: name).status.id
            #expect(try egress(name, in: environment).run == .direct)
            #expect(try egress(name, in: environment, "--mode", "blocked").applied == .detached)
            #expect(try await environment.eventually { try carrier(of: name, environment) == "0" })
            #expect(try environment.guestOutput(name, "echo", "agent") == "agent", "the agent still answers")
            #expect(try egress(name, in: environment, "--mode", "open").applied == .live)
            #expect(try await environment.eventually { try carrier(of: name, environment) == "1" })

            let limited = try egress(name, in: environment, "--mode", "allowlist", "--allow", "example.com")
            #expect(limited.restartNeeded)
            #expect(
                try await environment.eventually(timeout: .seconds(2), every: .milliseconds(100)) {
                    try carrier(of: name, environment) == "0"
                }, "off within 2 s")

            let sleep = HostSleep()
            defer { sleep.forget(in: environment) }
            try sleep.feign("asleep", for: id, in: environment)
            #expect(
                try await environment.eventually(timeout: .seconds(5)) {
                    try sleep.isPausedAsleep(name, in: environment)
                })
            try sleep.feign("awake", for: id, in: environment)
            #expect(
                try await environment.eventually(timeout: .seconds(5)) { try sleep.isRunning(name, in: environment) })
            try await Task.sleep(for: .seconds(10))
            #expect(try carrier(of: name, environment) == "0", "still off after the wake's join")
            #expect(try egress(name, in: environment).run == .detached)

            try environment.run(
                URL(filePath: "/bin/launchctl"), "kickstart", "-k",
                "gui/\(getuid())/\(IntegrationEnvironment.daemonLabel)")
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.virtualMachines().first { $0.name == name }?.state == .running
                }, "listed running after osmatesd restarted")
            try await Task.sleep(for: .seconds(10))
            let rejoined = try egress(name, in: environment)
            #expect(try carrier(of: name, environment) == "0", "still off after osmatesd restarted")
            #expect(rejoined.run == .detached && rejoined.restartNeeded, "\(rejoined)")

            try await restart(name, in: environment)
            #expect(try egress(name, in: environment).run == .filtered)
            #expect(try curl("https://example.org", in: name, environment) == 6)
            #expect(try egress(name, in: environment, "--mode", "open").run == .filtered)
            try await restart(name, in: environment)
            #expect(try egress(name, in: environment).run == .direct)
        }

        // A filtered run takes every change at once: blocked ends a running download within 2 s, Open lets
        // everything through again, and while Open the log takes only policy records (ADR-0086 decisions 4 and 16).
        @Test(.timeLimit(.minutes(30))) func changesThePolicyWhileRunning() async throws {
            let environment = try #require(environment)
            let server = try ByteServer(size: 1 << 36)
            defer { server.stop() }
            let name = try machine(
                "egress-live", ["--egress", "allowlist", "--allow", "tcp host:\(server.port)"], in: environment)
            defer { environment.remove(name) }
            let url = "http://\(try gateway(of: name, environment)):\(server.port)/"
            let pid = try environment.guestOutput(
                name, "/bin/sh", "-c", "nohup curl -s -o /dev/null \(url) >/dev/null 2>&1 & echo $!")
            try await Task.sleep(for: .seconds(3))
            #expect(
                try environment.exec(name, ["kill", "-0", pid]).exitCode == 0,
                "the download runs: \(evidence(of: name, environment))")
            let mark = try environment.lastEvent(of: name)
            #expect(try egress(name, in: environment, "--mode", "blocked").applied == .live)
            #expect(
                try await environment.eventually(timeout: .seconds(2), every: .milliseconds(100)) {
                    try environment.exec(name, ["kill", "-0", pid]).exitCode != 0
                }, "blocked ends the running download within 2 s")
            #expect(try environment.event("network access blocked", of: name, after: mark) != nil, "egressChanged")

            #expect(try egress(name, in: environment, "--mode", "open").applied == .live)
            let before = try environment.run(environment.cli, "vm", "logs", name, "--source", "egress")
                .split(separator: "\n").count
            #expect(try curl("\(url)1024", in: name, environment) == 0)
            #expect(try curl("https://example.org", in: name, environment) == 0)
            let after = try environment.run(environment.cli, "vm", "logs", name, "--source", "egress")
                .split(separator: "\n").dropFirst(before)
            #expect(after.allSatisfy { $0.contains(" policy ") }, "only policy records while open: \(after)")
        }

        // The packages preset lets apt reach the distribution's archive and nothing else (ADR-0086 decision 8).
        @Test(.timeLimit(.minutes(30))) func installsPackagesThroughPresetPackages() async throws {
            let environment = try #require(environment)
            let name = try machine(
                "egress-apt", ["--egress", "allowlist", "--allow", "preset:packages"], in: environment)
            defer { environment.remove(name) }
            let installed = try environment.exec(
                name,
                [
                    "/bin/sh", "-c",
                    "DEBIAN_FRONTEND=noninteractive apt-get -qq update && apt-get -qq install -y hello && hello",
                ])
            #expect(installed.exitCode == 0, "\(installed)")
            #expect(try curl("https://example.com", in: name, environment) == 6)
        }

        // Memory saved direct resumes detached under an allowlist, and memory saved detached gets its network back
        // under Open (ADR-0086 decision 6), on NAT and on a shared network.
        @Test(.timeLimit(.minutes(30)), arguments: ["nat", "shared:egress-saves"])
        func resumesSavedMemoryOnItsPath(network: String) async throws {
            let environment = try #require(environment)
            let name = try machine("egress-save", network: network, in: environment)
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "suspend", name)
            _ = try egress(name, in: environment, "--mode", "allowlist", "--allow", "example.com")
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            let status = try egress(name, in: environment)
            #expect(status.run == .detached && status.restartNeeded)
            #expect(try carrier(of: name, environment) == "0")
            _ = try egress(name, in: environment, "--mode", "blocked")
            try environment.run(environment.cli, "vm", "suspend", name)
            _ = try egress(name, in: environment, "--mode", "open")
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(
                try await environment.eventually(timeout: .seconds(10)) { try carrier(of: name, environment) == "1" })
            #expect(try curl("https://example.com", in: name, environment) == 0)
        }

        // A suspension saved on the filtered path resumes there, the Mac's port reached again within 10 s.
        @Test(.timeLimit(.minutes(30))) func resumesAFilteredSuspensionFiltered() async throws {
            let environment = try #require(environment)
            let server = try ByteServer(size: 1 << 20)
            defer { server.stop() }
            let name = try machine(
                "egress-resume", ["--egress", "allowlist", "--allow", "tcp host:\(server.port)"], in: environment)
            defer { environment.remove(name) }
            #expect(try egress(name, in: environment).run == .filtered)
            try environment.run(environment.cli, "vm", "suspend", name)
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(try egress(name, in: environment).run == .filtered, "the resume keeps the filtered path")
            let gateway = try gateway(of: name, environment)
            #expect(
                try await environment.eventually(timeout: .seconds(10)) {
                    try curl("http://\(gateway):\(server.port)/", in: name, environment) == 0
                }, "the Mac within 10 s of the resume: \(evidence(of: name, environment))")
        }

        // Memory a direct run saved while blocked took its network off reverts under Open with a new attachment:
        // the same boot, its carrier within 10 s and the Internet reached (ADR-0086 decision 3). A start from the disk
        // after memory that did not load would pass the rest.
        @Test(.timeLimit(.minutes(30))) func revertsDetachedMemoryOntoANewAttachment() async throws {
            let environment = try #require(environment)
            let name = try machine("egress-detached", in: environment)
            defer { environment.remove(name) }
            #expect(try egress(name, in: environment).run == .direct)
            #expect(try egress(name, in: environment, "--mode", "blocked").applied == .detached)
            #expect(try await environment.eventually { try carrier(of: name, environment) == "0" })
            let boot = try environment.guestOutput(name, "cat", "/proc/sys/kernel/random/boot_id")
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "off", "--memory")
            #expect(try egress(name, in: environment, "--mode", "open").applied == .live)
            try environment.run(environment.cli, "snapshot", "revert", name, "off")
            #expect(
                try await environment.eventually(timeout: .seconds(10)) { try carrier(of: name, environment) == "1" },
                "a new attachment within 10 s of the revert")
            #expect(
                try environment.guestOutput(name, "cat", "/proc/sys/kernel/random/boot_id") == boot,
                "the memory restored, not the disk started")
            #expect(try egress(name, in: environment).run == .direct)
            #expect(try curl("https://example.com", in: name, environment) == 0)
        }

        // Memory saved on the filtered path reverts there, with the filter on the policy of the moment, on NAT and on
        // a shared network.
        @Test(.timeLimit(.minutes(30)), arguments: ["nat", "shared:egress-reverts"])
        func revertsMemoryOnItsPath(network: String) async throws {
            let environment = try #require(environment)
            let server = try ByteServer(size: 1 << 20)
            defer { server.stop() }
            let name = try machine(
                "egress-revert", ["--egress", "allowlist", "--allow", "tcp host:\(server.port)"], network: network,
                in: environment)
            defer { environment.remove(name) }
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "warm", "--memory")
            #expect(try egress(name, in: environment, "--mode", "open").run == .filtered)
            try environment.run(environment.cli, "snapshot", "revert", name, "warm")
            let status = try egress(name, in: environment)
            #expect(
                status.run == .filtered && status.policy.mode == .open, "\(status) \(evidence(of: name, environment))")
            let gateway = try gateway(of: name, environment)
            #expect(
                try await environment.eventually(timeout: .seconds(10)) {
                    try curl("http://\(gateway):\(server.port)/", in: name, environment) == 0
                }, "\(evidence(of: name, environment))")
        }

        // 1 GiB each way between ByteServer and the guest, direct and filtered with a `host` rule in turn, three times
        // each, every transfer's SHA-256 checked. Each way the filtered median is at least OSMATES_EGRESS_RATIO (P1
        // (f)'s filtered-to-VZNAT ratio times 0.8; 0.10 until P1 (f) ran) of the direct one, and the filtered run's
        // CPU per GiB, the worker's and the Virtualization service's, at most OSMATES_EGRESS_CPU seconds (3.0 until
        // then). Every figure prints.
        @Test(.timeLimit(.minutes(90))) func keepsItsThroughput() async throws {
            let environment = try #require(environment)
            let ratio = ProcessInfo.processInfo.environment["OSMATES_EGRESS_RATIO"].flatMap(Double.init) ?? 0.10
            let cpuBound = ProcessInfo.processInfo.environment["OSMATES_EGRESS_CPU"].flatMap(Double.init) ?? 3.0
            let size = 1 << 30
            let server = try ByteServer(size: size)
            defer { server.stop() }
            let name = try machine("egress-speed", in: environment)
            defer { environment.remove(name) }
            let id = try environment.info(of: name).status.id
            let disk = MachineBundle(library: FileMachineStore.defaultLibrary, id: id).rootDisk
            _ = try environment.guestOutput(
                name, "/bin/sh", "-c", "head -c \(size) /dev/urandom > /var/tmp/upload && sync")
            let uploadHash = try environment.guestOutput(
                name, "/bin/sh", "-c", "sha256sum /var/tmp/upload | cut -c1-64")

            // Gbit/s down and up, each transfer's bytes checked by SHA-256.
            func transfers() throws -> (down: Double, up: Double) {
                let url = "http://\(try gateway(of: name, environment)):\(server.port)/"
                let down = try environment.guestOutput(
                    name, "/bin/sh", "-c", "curl -s -o /dev/null -w '%{speed_download}' \(url)")
                let hash = try environment.guestOutput(name, "/bin/sh", "-c", "curl -s \(url) | sha256sum | cut -c1-64")
                #expect(hash == ByteServer.sha256(ofFirst: size), "the download's bytes")
                let uploads = server.uploads.withLock { $0.count }
                let up = try environment.guestOutput(
                    name, "/bin/sh", "-c", "curl -s -o /dev/null -w '%{speed_upload}' -T /var/tmp/upload \(url)")
                #expect(
                    server.uploads.withLock { $0.dropFirst(uploads).first }
                        == ByteServer.Upload(
                            length: size, sha256: uploadHash), "the upload's bytes")
                return ((Double(down) ?? 0) * 8 / 1e9, (Double(up) ?? 0) * 8 / 1e9)
            }
            // The worker's and the Virtualization service's processor time.
            func cpu() throws -> Duration {
                let worker = try #require(try environment.info(of: name).status.workerProcessIdentifier)
                let service = try HostMemorySqueeze.machineProcess(holding: disk)
                return try IntegrationEnvironment.usage(of: worker).cpu + IntegrationEnvironment.usage(of: service).cpu
            }
            var direct: [(down: Double, up: Double)] = []
            var filtered: [(down: Double, up: Double)] = []
            var filteredCPU: [Double] = []
            for _ in 0..<3 {
                direct.append(try transfers())
                _ = try egress(name, in: environment, "--mode", "allowlist", "--allow", "tcp host:\(server.port)")
                try await restart(name, in: environment)
                let before = try cpu()
                filtered.append(try transfers())
                // Two downloads and an upload of 1 GiB each.
                filteredCPU.append((try cpu() - before) / .seconds(1) / 3)
                _ = try egress(name, in: environment, "--mode", "open")
                try await restart(name, in: environment)
            }
            func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
            let ratios = (
                down: median(filtered.map(\.down)) / median(direct.map(\.down)),
                up: median(filtered.map(\.up)) / median(direct.map(\.up))
            )
            print(
                "SF-05 throughput: direct \(direct) Gbit/s, filtered \(filtered) Gbit/s, ratio down \(ratios.down) "
                    + "up \(ratios.up), filtered CPU \(filteredCPU) s per GiB")
            #expect(ratios.down >= ratio && ratios.up >= ratio, "down \(ratios.down), up \(ratios.up)")
            #expect(median(filteredCPU) <= cpuBound, "\(filteredCPU) s per GiB")
        }

        // Blocked lets nothing out: every name answers NXDOMAIN, an address on the Internet and the Mac are refused at
        // once, and the readiness says so.
        @Test(.timeLimit(.minutes(20))) func blocksEveryConnection() async throws {
            let environment = try #require(environment)
            let server = try ByteServer(size: 1 << 20)
            defer { server.stop() }
            let name = try machine("egress-blocked", ["--egress", "blocked"], in: environment)
            defer { environment.remove(name) }
            let info = try environment.info(of: name)
            #expect(info.agent?.readiness?.network == .restricted(mode: .blocked))
            #expect(try curl("https://example.com", in: name, environment) == 6)
            for url in ["https://1.1.1.1", "http://\(try gateway(of: name, environment)):\(server.port)/"] {
                let started = ContinuousClock.now
                #expect(try curl(url, in: name, environment) != 0, "\(url)")
                #expect(ContinuousClock.now - started < .seconds(2), "\(url) refused at once")
            }
            let log = try environment.run(environment.cli, "vm", "logs", name, "--source", "egress")
            #expect(log.contains("blocked_mode"), "\(log.suffix(2000))")
        }

        @Test(.timeLimit(.minutes(20))) func readsTheLogByIdAfterDelete() async throws {
            let environment = try #require(environment)
            let name = try machine("egress-log", ["--egress", "blocked"], in: environment)
            let id = try environment.info(of: name).status.id
            #expect(try curl("https://example.com", in: name, environment) == 6)
            environment.remove(name)
            let log = try environment.run(environment.cli, "vm", "logs", id.description, "--source", "egress")
            #expect(log.contains("policy blocked"))
        }
    }
}

// SF-05 on the engine, where every frame crosses the filter in every mode and every change applies at once: Ubuntu
// 26.04 from a spec file, with no guest agent, so a cloud-init probe runs the checks and reports on the serial console,
// and a share carries the test's go-ahead when a step waits for one (ADR-0086).
extension IntegrationTests.Egress {
    // The default route's gateway and interface, and `timed <label> <command>`, which prints `<label>=<exit status>
    // <milliseconds>`.
    static let probePrelude = """
        gateway=$(ip route | awk '/^default/ { print $3; exit }')
        interface=$(ip route | awk '/^default/ { print $5; exit }')
        timed() {
          label=$1; shift; start=$(date +%s%N)
          "$@" > /dev/null 2>&1; status=$?
          echo "$label=$status $(( ($(date +%s%N) - start) / 1000000 ))"
        }
        """

    // The probe's lines between its markers, without the console's escape sequences.
    static func report(of spec: VirtualMachineSpec, in environment: IntegrationEnvironment) -> String {
        let console = IntegrationTests.HypervisorEngine.text(of: environment.console(of: spec))
        return console.split(separator: "EGRESSPROBE-BEGIN").last.map(String.init) ?? ""
    }

    // getty's login prompt on ttyAMA0 can sit in front of a probe's line.
    static func values(_ label: String, in report: String) -> [String] {
        let key = "\(label)="
        return report.split(separator: "\n").compactMap { line in
            line.ranges(of: key).last { range in
                range.lowerBound == line.startIndex || line[line.index(before: range.lowerBound)].isWhitespace
            }.map { String(line[$0.upperBound...]) }
        }
    }

    static func value(_ label: String, in report: String) -> String? {
        values(label, in: report).last
    }

    // A `timed` line's exit status and milliseconds.
    static func timed(_ label: String, in report: String) -> (status: Int, milliseconds: Int)? {
        let fields = value(label, in: report)?.split(separator: " ").compactMap { Int($0) } ?? []
        return fields.count == 2 ? (fields[0], fields[1]) : nil
    }

    func finished(_ spec: VirtualMachineSpec, in environment: IntegrationEnvironment) async throws -> Bool {
        try await environment.eventually(timeout: .seconds(420)) {
            environment.console(of: spec).contains("EGRESSPROBE-END")
        }
    }

    func remove(_ files: [URL]) {
        for file in files {
            try? FileManager.default.removeItem(at: file)
        }
    }

    // The Mac's ULA is read once the probe names its gateway, and handed over in a share.
    @Test(.timeLimit(.minutes(15))) func allowsOnlyListedDestinationsOnTheEngine() async throws {
        let environment = try #require(environment)
        let server = try ByteServer(size: 512 << 20)
        defer { server.stop() }
        let server6 = try ByteServer(size: 1 << 20, ipv6: true)
        defer { server6.stop() }
        let signal = environment.workDirectory.appending(path: "egress-ula-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: signal, withIntermediateDirectories: true)
        defer { remove([signal]) }
        let policy = EgressPolicy(
            mode: .allowlist,
            rules: try [
                "example.com", Self.rangeRule, "tcp host:\(server.port)", "tcp host:\(server6.port)",
                Self.rebindingName,
            ].map { try EgressRule($0) })
        let probe = """
            {
            modprobe virtiofs
            mkdir -p /mnt/shares
            mount -t virtiofs osmates /mnt/shares
            \(Self.probePrelude)
            cat > /tmp/refused.py <<'PY'
            \(Self.refusedQuery)
            PY
            cat > /tmp/second.py <<'PY'
            \(Self.secondHost)
            PY
            for second in $(seq 1 30); do ip -6 -o addr show scope global | grep -q ' fd' && break; sleep 1; done
            echo EGRESSPROBE-BEGIN
            echo "gateway=$gateway"
            timed allowed curl -sS -o /dev/null --max-time 10 https://example.com
            timed refused curl -sS -o /dev/null --max-time 10 https://example.org
            echo "edns=$(python3 /tmp/refused.py)"
            timed range curl -sS -o /dev/null --max-time 10 https://1.1.1.1
            if [ "$status" -ne 0 ]; then
              curl -v -o /dev/null --max-time 10 https://1.1.1.1 2>&1 | tail -40 | sed 's/^/range-verbose: /'
            fi
            timed outside curl -sS -o /dev/null --max-time 10 https://1.0.0.1
            echo "rebound=$(getent ahostsv4 \(Self.rebindingName) | awk '{ print $1; exit }')"
            timed rebinding curl -sS -o /dev/null --max-time 10 http://\(Self.rebindingName)/
            address=$(getent ahostsv4 example.com | awk '{ print $1; exit }')
            timed servername curl -sS -o /dev/null --max-time 10 --resolve example.org:443:$address https://example.org
            echo "second=$(python3 /tmp/second.py)"
            until [ -f /mnt/shares/signal/ula ]; do sleep 0.2; done
            ula=$(cat /mnt/shares/signal/ula)
            echo "ula=$ula"
            timed mac curl -g -sS -o /dev/null --max-time 10 http://[$ula]:\(server6.port)/
            ip -6 route replace default via $ula dev $interface
            timed route curl -g -sS -o /dev/null --max-time 10 http://[2606:4700:4700::1111]/
            for attempt in 1 2 3; do
              echo "download=$(curl -s -o /dev/null -w '%{size_download} %{speed_download}' http://$gateway:\(server.port)/)"
            done
            echo EGRESSPROBE-END
            } 2>&1 | while IFS= read -r line; do printf '%s\\n' "$line" > /dev/ttyAMA0; done
            """
        let (spec, files) = try await environment.startEngineLinux(
            named: "egress-engine", running: probe, network: .nat(macAddress: .randomLocallyAdministered()),
            shares: [SharedFolder(name: "signal", folder: signal)], egress: policy)
        defer { remove(files) }
        defer { environment.stop(spec) }

        #expect(
            try await environment.eventually(timeout: .seconds(420)) {
                Self.value("gateway", in: Self.report(of: spec, in: environment)) != nil
            }, "\(Self.report(of: spec, in: environment).suffix(2000))")
        let gateway = try #require(Self.value("gateway", in: Self.report(of: spec, in: environment)))
        let ula = try await MacServices.ula(ofBridgeHolding: gateway.trimmingCharacters(in: .whitespaces))
        try Data(ula.utf8).write(to: signal.appending(path: "ula"), options: .atomic)
        #expect(try await finished(spec, in: environment), "\(Self.report(of: spec, in: environment).suffix(2000))")
        let report = Self.report(of: spec, in: environment)
        #expect(Self.timed("allowed", in: report)?.status == 0, "\(report)")
        #expect(Self.timed("refused", in: report)?.status == 6, "\(report)")
        #expect(Self.value("edns", in: report) == "3 0 True", "NXDOMAIN, no SOA, EDE 15: \(report)")
        #expect(Self.timed("range", in: report)?.status == 0, "through the range rule: \(report)")
        let outside = try #require(Self.timed("outside", in: report), "\(report)")
        #expect(outside.status != 0 && outside.milliseconds < 2000, "refused fast: \(report)")
        #expect(Self.value("rebound", in: report) == "", "no address for a private answer: \(report)")
        #expect(Self.timed("rebinding", in: report)?.status == 6, "\(report)")
        let servername = try #require(Self.timed("servername", in: report), "\(report)")
        #expect(servername.status != 0 && servername.milliseconds < 1000, "a wrong server name is reset: \(report)")
        #expect(Self.value("second", in: report)?.hasPrefix("reset") == true, "\(report)")
        #expect(Self.timed("mac", in: report)?.status == 0, "the Mac's ULA through a host rule: \(report)")
        let route = try #require(Self.timed("route", in: report), "\(report)")
        #expect(route.status != 0 && route.milliseconds < 2000, "refused over the manual route: \(report)")
        let downloads = Self.values("download", in: report).map { $0.split(separator: " ").compactMap { Int($0) } }
        #expect(downloads.count == 3 && downloads.allSatisfy { $0.first == server.size }, "\(report)")
        let fastest = downloads.compactMap(\.last).max() ?? 0
        print("SF-05 engine: \(fastest * 8 / 1_000_000) Mbit/s from the Mac under an allowlist")
        #expect(fastest >= 375_000_000, "3 Gbit/s under an allowlist, got \(fastest * 8 / 1_000_000) Mbit/s")

        let log = try environment.run(environment.cli, "vm", "logs", spec.name, "--source", "egress")
        #expect(
            log.contains("(rule)") && log.contains("no_rule") && log.contains("name_mismatch")
                && log.contains("1.0.0.1:443"), "\(log.suffix(2000))")
        #expect(log.contains("\(Self.rebindingName) A refused (rebinding) 10.0.0.1"), "\(log.suffix(2000))")
        #expect(try environment.events(of: spec).contains { $0.contains("refused") })
    }

    // On a shared network, where neighbors are: a frame to any MAC but the Mac's is dropped, and logged as `link`.
    // Only the IPv4 neighbour is spoofed, so curl stays on IPv4.
    @Test(.timeLimit(.minutes(15))) func dropsFramesToAnotherMACOnTheEngine() async throws {
        let environment = try #require(environment)
        let probe = """
            {
            \(Self.probePrelude)
            echo EGRESSPROBE-BEGIN
            echo "route6=$(ip -6 route show default | head -1)"
            timed before curl -4 -sS -o /dev/null --max-time 10 https://example.com
            ip neigh replace $gateway lladdr 02:00:00:00:00:01 nud permanent dev $interface
            echo "neighbour=$(ip neigh show $gateway dev $interface)"
            timed spoofed curl -4 -sS -o /dev/null --max-time 10 https://example.com
            ip neigh del $gateway dev $interface
            timed after curl -4 -sS -o /dev/null --max-time 10 https://example.com
            echo EGRESSPROBE-END
            } 2>&1 | while IFS= read -r line; do printf '%s\\n' "$line" > /dev/ttyAMA0; done
            """
        let (spec, files) = try await environment.startEngineLinux(
            named: "egress-engine-mac", running: probe,
            network: .vmnet(
                network: NetworkSpec(name: "egress-engine"), ownership: .daemon,
                macAddress: .randomLocallyAdministered()),
            egress: EgressPolicy(mode: .allowlist, rules: [try EgressRule("example.com")]))
        defer { remove(files) }
        defer { environment.stop(spec) }

        #expect(try await finished(spec, in: environment), "\(Self.report(of: spec, in: environment).suffix(2000))")
        let report = Self.report(of: spec, in: environment)
        #expect(Self.timed("before", in: report)?.status == 0, "\(report)")
        #expect(Self.timed("spoofed", in: report).map { $0.status != 0 } == true, "\(report)")
        #expect(Self.timed("after", in: report)?.status == 0, "\(report)")
        let log = try environment.run(environment.cli, "vm", "logs", spec.name, "--source", "egress")
        #expect(log.contains("(link)"), "\(log.suffix(2000))")
    }

    // Blocked ends a running download within 2 s, Open lets everything through again, and while Open the log takes
    // only policy records. The probe waits for the test's go-ahead in a share before its Open checks.
    @Test(.timeLimit(.minutes(15))) func changesThePolicyWhileRunningOnTheEngine() async throws {
        let environment = try #require(environment)
        let server = try ByteServer(size: 1 << 36)
        defer { server.stop() }
        // No slash at its end: SharedFolder refuses one.
        let signal = environment.workDirectory.appending(path: "egress-signal-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: signal, withIntermediateDirectories: true)
        defer { remove([signal]) }
        let probe = """
            {
            modprobe virtiofs
            mkdir -p /mnt/shares
            mount -t virtiofs osmates /mnt/shares
            \(Self.probePrelude)
            echo EGRESSPROBE-BEGIN
            curl -s -o /dev/null http://$gateway:\(server.port)/ &
            download=$!
            sleep 3
            kill -0 $download && echo flow=running
            wait $download
            echo "ended=$?"
            until [ -f /mnt/shares/signal/open ]; do sleep 0.2; done
            timed host curl -sS -o /dev/null --max-time 10 http://$gateway:\(server.port)/1024
            timed open curl -sS -o /dev/null --max-time 10 https://example.org
            echo EGRESSPROBE-END
            } 2>&1 | while IFS= read -r line; do printf '%s\\n' "$line" > /dev/ttyAMA0; done
            """
        let (spec, files) = try await environment.startEngineLinux(
            named: "egress-engine-live", running: probe, network: .nat(macAddress: .randomLocallyAdministered()),
            shares: [SharedFolder(name: "signal", folder: signal)],
            egress: EgressPolicy(mode: .allowlist, rules: [try EgressRule("tcp host:\(server.port)")]))
        defer { remove(files) }
        defer { environment.stop(spec) }

        #expect(
            try await environment.eventually(timeout: .seconds(420)) {
                Self.value("flow", in: Self.report(of: spec, in: environment)) == "running"
            }, "\(Self.report(of: spec, in: environment).suffix(2000))")
        #expect(try egress(spec.name, in: environment).run == .filtered)
        let mark = try environment.lastEvent(of: spec)
        #expect(try egress(spec.name, in: environment, "--mode", "blocked").applied == .live)
        #expect(
            try await environment.eventually(timeout: .seconds(2), every: .milliseconds(100)) {
                Self.value("ended", in: Self.report(of: spec, in: environment)) != nil
            }, "blocked ends the running download within 2 s")
        #expect(try environment.event("network access blocked", of: spec, after: mark) != nil, "egressChanged")

        #expect(try egress(spec.name, in: environment, "--mode", "open").applied == .live)
        let before = try environment.run(environment.cli, "vm", "logs", spec.name, "--source", "egress")
            .split(separator: "\n").count
        try Data().write(to: signal.appending(path: "open"))
        #expect(try await finished(spec, in: environment), "\(Self.report(of: spec, in: environment).suffix(2000))")
        let report = Self.report(of: spec, in: environment)
        #expect(Self.timed("host", in: report)?.status == 0, "\(report)")
        #expect(Self.timed("open", in: report)?.status == 0, "\(report)")
        let after = try environment.run(environment.cli, "vm", "logs", spec.name, "--source", "egress")
            .split(separator: "\n").dropFirst(before)
        #expect(after.allSatisfy { $0.contains(" policy ") }, "only policy records while open: \(after)")
    }

    // The packages preset lets apt reach Ubuntu's ports archive, and nothing else.
    @Test(.timeLimit(.minutes(15))) func installsPackagesThroughPresetPackagesOnTheEngine() async throws {
        let environment = try #require(environment)
        let probe = """
            {
            \(Self.probePrelude)
            echo EGRESSPROBE-BEGIN
            export DEBIAN_FRONTEND=noninteractive
            apt-get -o DPkg::Lock::Timeout=300 -qq update > /tmp/apt.log 2>&1
            echo "update=$?"
            apt-get -o DPkg::Lock::Timeout=300 -qq install -y jq >> /tmp/apt.log 2>&1
            echo "install=$?"
            tail -5 /tmp/apt.log
            echo "jq=$(echo '{"a": 1}' | jq -c .a)"
            timed elsewhere curl -sS -o /dev/null --max-time 10 https://example.com
            echo EGRESSPROBE-END
            } 2>&1 | while IFS= read -r line; do printf '%s\\n' "$line" > /dev/ttyAMA0; done
            """
        let (spec, files) = try await environment.startEngineLinux(
            named: "egress-engine-apt", running: probe, network: .nat(macAddress: .randomLocallyAdministered()),
            egress: EgressPolicy(mode: .allowlist, rules: [try EgressRule("preset:packages")]))
        defer { remove(files) }
        defer { environment.stop(spec) }

        #expect(try await finished(spec, in: environment), "\(Self.report(of: spec, in: environment).suffix(2000))")
        let report = Self.report(of: spec, in: environment)
        #expect(Self.value("update", in: report) == "0" && Self.value("install", in: report) == "0", "\(report)")
        #expect(Self.value("jq", in: report) == "1", "\(report)")
        #expect(Self.timed("elsewhere", in: report)?.status == 6, "\(report)")
    }
}
