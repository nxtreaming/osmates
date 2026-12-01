import Foundation
import OSMatesDomain
import Testing

// No filtered run reaches a loopback-only service; `host` is the Mac elsewhere (ADR-0153).
extension IntegrationTests {
    @Suite(.serialized) struct HostLoopback {
        let environment = IntegrationEnvironment.current

        static let fixtures = URL(filePath: #filePath).deletingLastPathComponent().appending(
            path: "Fixtures", directoryHint: .isDirectory)
        static let loopbackForms = [
            "127.0.0.1", "127.0.0.2", "0.0.0.0", "::1", "::", "::ffff:127.0.0.1", "ff01::1", "fe80::1",
        ]
        static let groups = ["ff02::1", "ff02::fb", "ff02::1:2"]

        // UDP to the bridge's IPv6 address at the IPv6 wildcard's port: what `host` lets through to any6.
        static func bridgeControl(_ services: MacServices) -> String {
            "udp \(services.bridge6 ?? "-") \(services.base + 5) mac"
        }

        static func fragmentedError(_ services: MacServices) -> String {
            "fragerror \(services.bridge6 ?? "-") 0 mac"
        }

        // One round's frames labelled `<kind> <destination> <port>`; UDP from `sourcePort`, TCP from the next.
        static func plan(
            _ services: MacServices, nonce: String, subnetBroadcast: String, sourcePort: UInt16 = 40000
        ) throws -> [[String: Any]] {
            guard let bridge6 = services.bridge6, let bridgePair = services.bridgePair else {
                throw MacServices.Failure(description: "no UDP pair on \(services.bridge)'s IPv6 address")
            }
            var plan: [[String: Any]] = []
            func add(
                _ kind: String, _ destination: String, _ port: UInt16, mac: String = "auto", extra: [String: Any] = [:]
            ) {
                let source = destination.contains(":") ? (destination.hasPrefix("fe80") ? "ll" : "v6") : "v4"
                let label = "\(kind) \(destination) \(port)\(mac == "mac" ? " mac" : "")"
                var entry: [String: Any] = [
                    "kind": kind, "src": source, "dst": destination, "dport": Int(port), "data": "\(nonce) \(label)",
                    "label": label, "mac": mac, "sport": Int(kind == "syn" ? sourcePort + 1 : sourcePort),
                ]
                entry.merge(extra) { $1 }
                plan.append(entry)
            }
            for destination in loopbackForms + [services.gateway] + [services.lan].compactMap(\.self) {
                for offset in 0..<6 {
                    let port = services.base + UInt16(offset)
                    add("udp", destination, port, mac: "mac")
                    add("syn", destination, port, mac: "mac")
                }
                add("echo", destination, 0, mac: "mac")
            }
            for group in groups {
                add("udp", group, services.multicastPort)
                add("udp", group, services.multicastPort, mac: "mac")
            }
            for broadcast in [subnetBroadcast, "255.255.255.255", "224.0.0.1"] {
                add("udp", broadcast, services.base + 4, mac: "mac")
            }
            let pair = services.loopbackPair
            add(
                "error", services.gateway, 0, mac: "mac",
                extra: [
                    "quote": [
                        "src": "127.0.0.1", "sport": Int(pair.local), "dst": "127.0.0.1", "dport": Int(pair.remote),
                    ]
                ])
            add("udp", bridge6, services.base + 5, mac: "mac")
            add(
                "error", bridge6, 0, mac: "mac",
                extra: ["quote": ["src": "::1", "sport": 53, "dst": "::1", "dport": 5353]])
            add(
                "fragerror", bridge6, 0, mac: "mac",
                extra: [
                    "quote": [
                        "src": bridge6, "sport": Int(bridgePair.local), "dst": bridgePair.remote,
                        "dport": Int(services.base + 10),
                    ]
                ])
            plan.append(["kind": "ra", "dst": "ff02::2"])
            return plan
        }

        // The round's frames sent from the guest as root; its output, the advertisement's flags among it.
        func send(_ plan: [[String: Any]], from name: String, in environment: IntegrationEnvironment) throws -> String {
            let file = environment.workDirectory.appending(path: "hostnet-plan-\(UUID().uuidString.prefix(6)).json")
            try JSONSerialization.data(withJSONObject: plan).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            for (source, target) in [
                (file, "/tmp/plan.json"), (Self.fixtures.appending(path: "raw-frames.py"), "/tmp/raw-frames.py"),
            ] {
                try environment.run(environment.cli, "vm", "copy", source.path, "\(name):\(target)")
            }
            return try environment.guestOutput(name, "python3", "/tmp/raw-frames.py", "/tmp/plan.json")
        }

        func machine(
            _ prefix: String, _ options: [String], network: String = "nat", in environment: IntegrationEnvironment
        )
            throws -> String
        {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try IntegrationEnvironment.run(
                environment.cli,
                ["vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates"] + options)
            if network != "nat" { try environment.run(environment.cli, "vm", "set", name, "--network", network) }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            return name
        }

        // The Mac is the subnet's first address; host-only DHCP names the guest its own router.
        func gateway(of name: String, in environment: IntegrationEnvironment) throws -> String {
            try environment.guestOutput(
                name, "python3", "-c",
                "import ipaddress, subprocess; a = subprocess.run(['ip', '-4', '-o', 'addr', 'show', 'scope', 'global'], "
                    + "capture_output=True, text=True).stdout.split(); "
                    + "print(ipaddress.ip_interface(a[3]).network.network_address + 1)")
        }

        func subnetBroadcast(of name: String, in environment: IntegrationEnvironment) throws -> String {
            try environment.guestOutput(
                name, "/bin/sh", "-c",
                "ip -o -4 addr show scope global | awk '{ for (i = 1; i < NF; i++) if ($i == \"brd\") print $(i + 1) }' | head -1"
            )
        }

        // `sentFragmentedError`: the guest sent the fragmented ICMPv6 error the SO_ERROR check needs.
        func expectsNothingOnLoopback(
            _ services: MacServices, nonce: String, sentFragmentedError: Bool,
            sourceLocation: SourceLocation = #_sourceLocation
        ) {
            for service in ["loopback4", "loopback6", "multicast-loopback6"] {
                #expect(
                    services.labels(of: service, nonce: nonce).isEmpty,
                    "\(service): \(services.labels(of: service, nonce: nonce))", sourceLocation: sourceLocation)
            }
            #expect(
                MacServices.error(of: services.loopbackPair.socket) == 0, "loopback pair SO_ERROR",
                sourceLocation: sourceLocation)
            #expect(sentFragmentedError, "the guest sent the fragmented error", sourceLocation: sourceLocation)
            if let pair = services.bridgePair {
                #expect(MacServices.error(of: pair.socket) == 0, "bridge pair SO_ERROR", sourceLocation: sourceLocation)
            } else {
                Issue.record("no bridge pair", sourceLocation: sourceLocation)
            }
        }

        // The Mac at `.1`, the wildcard, its LAN address when it has one, and the bridge's IPv6 address.
        func expectsTheMac(
            reached: Bool, _ services: MacServices, nonce: String, round: String,
            sourceLocation: SourceLocation = #_sourceLocation
        ) {
            for service in ["gateway4", "any4"] + (services.lan == nil ? [] : ["lan4"]) {
                let labels = services.labels(of: service, nonce: nonce).subtracting(["tcp"])
                #expect(
                    labels.isEmpty != reached, "\(round): \(service) got \(labels.sorted())",
                    sourceLocation: sourceLocation)
            }
            let any6 = services.labels(of: "any6", nonce: nonce)
            #expect(
                any6.contains(Self.bridgeControl(services)) == reached,
                "\(round): the bridge's IPv6 address, any6 got \(any6.sorted())", sourceLocation: sourceLocation)
        }

        func sentFragmentedError(_ output: String, _ services: MacServices) -> Bool {
            output.split(separator: "\n").contains { $0 == "sent " + Self.fragmentedError(services) }
        }

        static func hostRules(_ base: UInt16) -> [String] {
            ["--allow", "tcp host:\(base)-\(base + 10)", "--allow", "udp host:\(base)-\(base + 10)"]
        }

        @Test(.timeLimit(.minutes(30)), arguments: ["nat", "host-only:hostnet"])
        func staysOffTheLoopbackWhenFiltered(network: String) async throws {
            let environment = try #require(environment)
            let base = MacServices.randomBase()
            let name = try machine(
                "hostnet",
                ["--egress", "allowlist", "--allow", "[::/0]", "--allow", "0.0.0.0/0"] + Self.hostRules(base),
                network: network, in: environment)
            defer { environment.remove(name) }
            let services = try await MacServices(gateway: try gateway(of: name, in: environment), base: base)
            defer { services.stop() }
            let broadcast = try subnetBroadcast(of: name, in: environment)
            let nonce = "mark-\(UUID().uuidString.prefix(8))"
            let output = try send(
                Self.plan(services, nonce: nonce, subnetBroadcast: broadcast), from: name, in: environment)
            print("Host loopback \(network) allowlist: \(output.split(separator: "\n").filter { $0.hasPrefix("ra") })")
            try await Task.sleep(for: .seconds(2))
            expectsNothingOnLoopback(services, nonce: nonce, sentFragmentedError: sentFragmentedError(output, services))
            expectsTheMac(reached: true, services, nonce: nonce, round: "\(network) allowlist")
            try environment.run(environment.cli, "vm", "egress", name, "--mode", "blocked")
            let blocked = "mark-\(UUID().uuidString.prefix(8))"
            let blockedOutput = try send(
                Self.plan(services, nonce: blocked, subnetBroadcast: broadcast), from: name, in: environment)
            try await Task.sleep(for: .seconds(2))
            for service in MacServices.Service.allCases.map(\.rawValue) {
                #expect(
                    services.labels(of: service, nonce: blocked).subtracting(["tcp"]).isEmpty, "\(service) in blocked")
            }
            expectsNothingOnLoopback(
                services, nonce: blocked, sentFragmentedError: sentFragmentedError(blockedOutput, services))
            let log = try environment.run(environment.cli, "vm", "logs", name, "--source", "egress")
            #expect(log.contains("loopback"), "\(log.suffix(2000))")
            #expect(log.contains("ff01::1"), "interface-local multicast is a loopback record")
            // Fresh source ports: the blocked round's refused tuples stay refused for a minute.
            try environment.run(environment.cli, "vm", "egress", name, "--mode", "open")
            let info = try environment.run(environment.cli, "vm", "info", name)
            #expect(info.contains(MacReach.allButLoopback.sentence), "\(info)")
            #expect(info.contains("After a restart: " + MacReach.kernel.sentence), "\(info)")
            let open = "mark-\(UUID().uuidString.prefix(8))"
            let openOutput = try send(
                Self.plan(services, nonce: open, subnetBroadcast: broadcast, sourcePort: 42000), from: name,
                in: environment)
            try await Task.sleep(for: .seconds(2))
            expectsNothingOnLoopback(
                services, nonce: open, sentFragmentedError: sentFragmentedError(openOutput, services))
            expectsTheMac(reached: true, services, nonce: open, round: "\(network) open")
        }

        @Test(.timeLimit(.minutes(20))) func rangesNeverReachTheMac() async throws {
            let environment = try #require(environment)
            let name = try machine(
                "hostnet-ranges", ["--egress", "allowlist", "--allow", "0.0.0.0/0", "--allow", "[::/0]"],
                in: environment)
            defer { environment.remove(name) }
            let services = try await MacServices(gateway: try gateway(of: name, in: environment))
            defer { services.stop() }
            let broadcast = try subnetBroadcast(of: name, in: environment)
            let nonce = "mark-\(UUID().uuidString.prefix(8))"
            let output = try send(
                Self.plan(services, nonce: nonce, subnetBroadcast: broadcast), from: name, in: environment)
            try await Task.sleep(for: .seconds(2))
            expectsNothingOnLoopback(services, nonce: nonce, sentFragmentedError: sentFragmentedError(output, services))
            for service in ["gateway4", "lan4"] {
                #expect(
                    services.labels(of: service, nonce: nonce).isEmpty, "\(service) is the Mac's, no range reaches it")
            }
            #expect(
                !services.labels(of: "any6", nonce: nonce).contains(Self.bridgeControl(services)),
                "[::/0] does not reach the bridge's IPv6 address")
            let any4 = services.labels(of: "any4", nonce: nonce)
            #expect(
                !any4.contains {
                    $0.hasPrefix("udp \(broadcast)") || $0.contains("255.255.255.255") || $0.contains("224.0.0.1")
                }, "\(any4)")
            #expect(services.labels(of: "multicast-any6", nonce: nonce).isEmpty)
            let log = try environment.run(environment.cli, "vm", "logs", name, "--source", "egress")
            #expect(log.contains("(host)") || log.contains(" host"), "\(log.suffix(2000))")
            #expect(log.contains("link"))
            #expect(!Self.groups.contains { log.contains(" \($0)") }, "no record names an IPv6 group")
            let curl = try environment.exec(
                name, ["curl", "-v", "-sS", "-o", "/dev/null", "--max-time", "10", "https://1.1.1.1"])
            if curl.exitCode != 0 {
                let detail =
                    "curl exit \(curl.exitCode.map(String.init) ?? "missing")\n"
                    + String(decoding: curl.standardError, as: UTF8.self)
                Attachment.record(detail, named: "\(name)-range-tls.txt")
                print(detail)
            }
            #expect(curl.exitCode == 0, "1.1.1.1:443 through 0.0.0.0/0")
        }

        @Test(.timeLimit(.minutes(20))) func aFilteredRunSetOpenSaysSo() async throws {
            let environment = try #require(environment)
            let name = try machine("hostnet-open", ["--egress", "blocked"], in: environment)
            defer { environment.remove(name) }
            let services = try await MacServices(gateway: try gateway(of: name, in: environment))
            defer { services.stop() }
            try environment.run(environment.cli, "vm", "egress", name, "--mode", "open")
            let info = try environment.run(environment.cli, "vm", "info", name)
            #expect(info.contains(MacReach.allButLoopback.sentence), "\(info)")
            #expect(info.contains("After a restart: " + MacReach.kernel.sentence), "\(info)")
            let broadcast = try subnetBroadcast(of: name, in: environment)
            let nonce = "mark-\(UUID().uuidString.prefix(8))"
            let output = try send(
                Self.plan(services, nonce: nonce, subnetBroadcast: broadcast), from: name, in: environment)
            try await Task.sleep(for: .seconds(2))
            expectsNothingOnLoopback(services, nonce: nonce, sentFragmentedError: sentFragmentedError(output, services))
            expectsTheMac(reached: true, services, nonce: nonce, round: "open")
        }

        // A direct run keeps macOS's behaviour; whether ::1 is reached is what `vm info` says.
        @Test(.timeLimit(.minutes(20))) func aDirectRunIsWhatVmInfoSays() async throws {
            let environment = try #require(environment)
            let name = try machine("hostnet-direct", [], in: environment)
            defer { environment.remove(name) }
            let services = try await MacServices(gateway: try gateway(of: name, in: environment))
            defer { services.stop() }
            let broadcast = try subnetBroadcast(of: name, in: environment)
            let nonce = "mark-\(UUID().uuidString.prefix(8))"
            let output = try send(
                Self.plan(services, nonce: nonce, subnetBroadcast: broadcast), from: name, in: environment)
            try await Task.sleep(for: .seconds(2))
            #expect(services.labels(of: "loopback4", nonce: nonce).subtracting(["tcp"]).isEmpty, "XNU drops 127/8")
            let loopback6 = services.labels(of: "loopback6", nonce: nonce).union(
                services.labels(of: "multicast-loopback6", nonce: nonce))
            let info = try environment.run(environment.cli, "vm", "info", name)
            print(
                "Host loopback direct: ::1 got \(loopback6.sorted()); \(output.split(separator: "\n").filter { $0.hasPrefix("ra") })"
            )
            #expect(info.contains(MacReach.kernel.sentence), "\(info)")
            if loopback6.isEmpty {
                Issue.record("::1 got nothing on this kernel: the direct line overstates what reaches ::1")
            }
        }

        // Ubuntu 26.04 on the engine: Open, allowlist with host rules, blocked, each after a go-ahead in a share.
        @Test(.timeLimit(.minutes(20))) func staysOffTheLoopbackOnTheEngine() async throws {
            let environment = try #require(environment)
            // No slash at its end: SharedFolder refuses one.
            let signal = environment.workDirectory.appending(path: "hostnet-signal-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: signal, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: signal) }
            let script = try String(contentsOf: Self.fixtures.appending(path: "raw-frames.py"), encoding: .utf8)
            try script.write(to: signal.appending(path: "raw-frames.py"), atomically: true, encoding: .utf8)
            let probe = """
                {
                modprobe virtiofs
                mkdir -p /mnt/shares
                mount -t virtiofs osmates /mnt/shares
                for second in $(seq 1 30); do ip -6 -o addr show scope global | grep -q ' fd' && break; sleep 1; done
                echo "gateway=$(ip route | awk '/^default/ { print $3; exit }')"
                echo "broadcast=$(ip -o -4 addr show scope global | awk '{ for (i = 1; i < NF; i++) if ($i == "brd") print $(i + 1) }' | head -1)"
                echo EGRESSPROBE-BEGIN
                for round in open allowlist blocked; do
                  until [ -f /mnt/shares/signal/$round.json ]; do sleep 0.2; done
                  python3 /mnt/shares/signal/raw-frames.py /mnt/shares/signal/$round.json 2>&1 \\
                    | sed -n "s/^sent fragerror .*/fragerror-sent=$round/p"
                  echo "round=$round"
                done
                echo EGRESSPROBE-END
                } 2>&1 | while IFS= read -r line; do printf '%s\\n' "$line" > /dev/ttyAMA0; done
                """
            let (spec, files) = try await environment.startEngineLinux(
                named: "hostnet-engine", running: probe, network: .nat(macAddress: .randomLocallyAdministered()),
                shares: [SharedFolder(name: "signal", folder: signal)], egress: .open)
            defer { for file in files { try? FileManager.default.removeItem(at: file) } }
            defer { environment.stop(spec) }
            func console() -> String { IntegrationTests.HypervisorEngine.text(of: environment.console(of: spec)) }
            #expect(
                try await environment.eventually(timeout: .seconds(420)) {
                    IntegrationTests.Egress.value("gateway", in: console()) != nil
                })
            let started = console()
            let gateway = try #require(IntegrationTests.Egress.value("gateway", in: started))
            let broadcast = IntegrationTests.Egress.value("broadcast", in: started) ?? "255.255.255.255"
            let services = try await MacServices(gateway: gateway.trimmingCharacters(in: .whitespacesAndNewlines))
            defer { services.stop() }
            var nonces: [String: String] = [:]
            for round in ["open", "allowlist", "blocked"] {
                switch round {
                case "allowlist":
                    try IntegrationEnvironment.run(
                        environment.cli,
                        ["vm", "egress", spec.name, "--mode", "allowlist"] + Self.hostRules(services.base))
                case "blocked":
                    try environment.run(environment.cli, "vm", "egress", spec.name, "--mode", "blocked")
                default: break
                }
                let nonce = "mark-\(UUID().uuidString.prefix(8))"
                nonces[round] = nonce
                let plan = try Self.plan(services, nonce: nonce, subnetBroadcast: broadcast)
                try JSONSerialization.data(withJSONObject: plan).write(to: signal.appending(path: "\(round).json"))
                #expect(
                    try await environment.eventually(timeout: .seconds(120)) {
                        console().contains("round=\(round)")
                    }, "the \(round) round ran")
                try await Task.sleep(for: .seconds(2))
                expectsNothingOnLoopback(
                    services, nonce: nonce, sentFragmentedError: console().contains("fragerror-sent=\(round)"))
                expectsTheMac(reached: round != "blocked", services, nonce: nonce, round: round)
                if round == "open" {
                    // Read before the policy changes: Open's loopback refusals reach the log (ADR-0153 point 12).
                    var log = ""
                    let refusal = "127.0.0.1:\(services.base) refused (loopback)"
                    #expect(
                        try await environment.eventually(timeout: .seconds(30)) {
                            log = try environment.run(environment.cli, "vm", "logs", spec.name, "--source", "egress")
                            return log.contains(refusal)
                        }, "Open logs its loopback refusals: \(log.suffix(2000))")
                    let traffic = log.split(separator: "\n").filter { !$0.contains(" policy ") }
                    #expect(
                        !traffic.isEmpty && traffic.allSatisfy { $0.contains("(loopback)") },
                        "Open logs nothing it allowed: \(traffic.suffix(20))")
                }
            }
            let events = try environment.run(environment.cli, "vm", "events", spec.name)
            #expect(events.contains("loopback"), "\(events.suffix(2000))")
        }
    }
}
