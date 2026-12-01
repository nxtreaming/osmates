import Foundation
import OSMatesDomain
import Testing

// ADR-0078: a machine's network starts within limits or the machine stops with the host's reason, and the worker
// checks the guest's network, name service and clock once its agent answers. scripts/test/network-matrix.sh runs the suite
// again with OSMATES_NETWORK_CONDITION set to the row it put the Mac in; OSMATES_NETWORK_MATRIX_WINDOWS names a Windows
// machine on the engine, a clone the person made, OSMATES_NETWORK_TUNNEL the utun of the row's tunnel, and
// OSMATES_NETWORK_MARKER the file the script waits for before it stops or kills the network sharing service.
// OSMATES_NETWORK_TIMING=1 times the starts and restores the limits are set from. One machine runs at a time.
extension IntegrationTests {
    @Suite struct NetworkStart {
        let environment = IntegrationEnvironment.current
        static let condition = IntegrationEnvironment.setting("OSMATES_NETWORK_CONDITION")
        static let windows = IntegrationEnvironment.setting("OSMATES_NETWORK_MATRIX_WINDOWS")
        static let tunnel = IntegrationEnvironment.setting("OSMATES_NETWORK_TUNNEL")
        static let marker = IntegrationEnvironment.setting("OSMATES_NETWORK_MARKER").map { URL(filePath: $0) }
        static let timesStarts = IntegrationEnvironment.setting("OSMATES_NETWORK_TIMING") != nil
        // Set once osmatesd's LastNetworkedSystem holds macOS 27.0 (26A428) and the Mac runs another: the refused start
        // then names that change (ADR-0104).
        static let seededSystem = IntegrationEnvironment.setting("OSMATES_NETWORK_SEEDED_SYSTEM") != nil
        static let startBound = Duration.seconds(30)
        // From the service's resume: up to 60 s until a call tries again after one that did not answer, and a start.
        static let resumeBound = Duration.seconds(75)

        // MARK: - Every run

        // A library Linux machine on Virtualization.framework and, when the matrix names one, a Windows machine on the
        // engine, one after the other: running, then connected with a set clock, each step's time in the worker's log.
        @Test(.timeLimit(.minutes(20)))
        func startsWithANetworkOnBothEngines() async throws {
            let environment = try #require(environment)
            guard Self.condition == nil || ["stealth-on", "stealth-off"].contains(Self.condition) else { return }
            if Self.condition != nil {
                print("The Mac's firewall: \(Self.firewall(in: environment))")
            }
            let name = try makeLinux(in: environment)
            defer { environment.remove(name) }
            try checkStart(of: name, in: environment)
            try await environment.stopsAndWaits(name)
            if let windows = Self.windows {
                defer { _ = try? environment.run(environment.cli, "vm", "stop", windows) }
                try checkStart(of: windows, in: environment)
            }
        }

        // ADR-0008 decision 1 for machines on NAT: on a network of the worker's own, two machines get /24s of their
        // own. Whether the second reaches the first is recorded, not asserted.
        @Test(
            .timeLimit(.minutes(5)),
            .requiresTwoGuests("Its check is that two machines on NAT get networks of their own"))
        func aVirtualizationMachineOnNATHasANetworkOfItsOwn() async throws {
            let environment = try #require(environment)
            guard Self.condition == nil else { return }
            let first = try environment.makeMachine(
                named: "nw-nat-first", network: .nat(macAddress: .randomLocallyAdministered()))
            defer { environment.stop(first.spec) }
            try environment.start(first)
            let address = try #require(try await environment.guestAddress(of: first.spec))
            let second = try environment.makeMachine(
                named: "nw-nat-second", network: .nat(macAddress: .randomLocallyAdministered()),
                kernelOptions: "osmates.peer=\(address)")
            defer { environment.stop(second.spec) }
            try environment.start(second)
            let other = try #require(try await environment.guestAddress(of: second.spec))
            let peer = try await environment.waitForConsole(second.spec, containing: "OSMATES-TEST-GUEST peer=")
            print("\(address) and \(other); \(peer ?? "no peer check")")
            #expect(Self.network(of: address) != Self.network(of: other), "\(address) and \(other)")
        }

        // A revert to memory renews the guest's address on the run's network and checks it again. The new worker's
        // network can take the saved run's /24, and the guest may keep its address then, so the check is that the
        // address is on the network whose name servers the guest reaches now, not that it changed. Readiness reads
        // `unchecked` when the Mac's name servers are behind a tunnel: run it without one.
        @Test(.timeLimit(.minutes(20)))
        func revertsToMemoryOnANewSubnet() async throws {
            let environment = try #require(environment)
            guard Self.condition == nil else { return }
            let name = try makeLinux(in: environment)
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            let before = try #require(try addresses(of: name, in: environment).first)
            try environment.run(environment.cli, "snapshot", "create", name, "--name", "warm", "--memory")
            let mark = try environment.lastEvent(of: name)
            let reverted = ContinuousClock.now
            try environment.run(environment.cli, "snapshot", "revert", name, "warm")
            let connected = try await environment.eventually(timeout: .seconds(60)) {
                try environment.event("the guest's network: connected", of: name, after: mark) != nil
            }
            let events = try environment.events(of: name, after: mark)
            #expect(connected, "\(events)")
            print(
                "The reverted guest was connected \(ContinuousClock.now - reverted) after the revert; before \(before), now \(try addresses(of: name, in: environment))."
            )
            let after = try #require(try addresses(of: name, in: environment).first)
            let gateway = try environment.guestOutput(
                name, "sh", "-c", "ip -4 route show default | awk '{ print $3; exit }'")
            #expect(Self.network(of: after) == Self.network(of: gateway), "address \(after), default route \(gateway)")
        }

        // `vm start --no-network`: no device, readiness off, saved memory keeps the choice, the next start has its
        // network back. A spec file's machine is refused the option.
        @Test(.timeLimit(.minutes(20)))
        func startsOnceWithoutANetwork() async throws {
            let environment = try #require(environment)
            guard Self.condition == nil else { return }
            let name = try makeLinux(in: environment)
            defer { environment.remove(name) }
            try startWithoutNetwork(name, in: environment)
            let info = try environment.info(of: name)
            #expect(info.agent?.guest?.addresses.allSatisfy { $0.interface == "lo" } != false, "\(info)")
            #expect(info.configuration?.network != nil, "the configuration keeps its network")

            let snapshot = try JSONDecoder.iso8601.decode(
                SnapshotRecord.self,
                from: Data(
                    environment.run(
                        environment.cli, "snapshot", "create", name, "--name", "off", "--memory", "--json"
                    ).utf8))
            #expect(snapshot.withoutNetwork)
            try environment.run(environment.cli, "snapshot", "revert", name, "off")
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    try environment.info(of: name).agent?.readiness?.network == .off
                })
            try await environment.stopsAndWaits(name)

            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            #expect(try environment.info(of: name).agent?.readiness?.network == .connected)
            let specFile = try environment.makeMachine(named: "nw-spec-file")
            let refusal = environment.failure(["vm", "start", specFile.url.path, "--no-network"])
            #expect(refusal?.contains("--no-network starts a library machine") == true, "\(refusal ?? "started")")
        }

        // A network whose external interface the Mac does not have: the start ends within the bound, failed with the
        // host's reason if vmnet refuses it. What vmnet does with it is recorded; nothing on the Mac changes.
        @Test(.timeLimit(.minutes(5)))
        func failsWithTheHostsReasonWhenVmnetRefuses() async throws {
            let environment = try #require(environment)
            guard Self.condition == nil else { return }
            let network = NetworkSpec(name: "nw-refused", externalInterface: "nw0")
            let machine = try environment.makeMachine(
                named: "nw-refused",
                network: .vmnet(network: network, ownership: .worker, macAddress: .randomLocallyAdministered()))
            defer { environment.stop(machine.spec) }
            let requested = ContinuousClock.now
            try environment.start(machine)
            let (status, took, _) = try await Self.waitWhileStarting(from: requested) {
                try environment.status(of: machine.spec)
            }
            print(
                "On an external interface the Mac lacks, \(machine.spec.name) was \(status?.state.rawValue ?? "unknown") after \(took): \(status?.detail ?? "")"
            )
            #expect(status?.state != .starting, "\(took)")
            // A vmnet that takes nw0 proves nothing of the failure's words (ADR-0104).
            guard status?.state == .failed else {
                try Test.cancel("vmnet accepted nw0, so no failure was worded: \(String(describing: status))")
            }
            let failure = try #require(status?.failure, "\(String(describing: status))")
            #expect(failure.code == "networkUnavailable", "\(failure)")
            #expect(failure.problem.description.contains("making the machine's network"), "\(failure)")
            #expect(failure.suggestion?.isEmpty == false && failure.actions.isEmpty, "a spec file's machine")
            #expect(status?.detail?.hasPrefix("The network could not start") == true)
            if Self.seededSystem {
                #expect(failure.problem.description.contains("macOS changed from 27.0 (26A428) to"), "\(failure)")
            } else {
                print("No OSMATES_NETWORK_SEEDED_SYSTEM: the failure's macOS change is not checked.")
            }
        }

        // The starts and restores ADR-0078's limits are four times: 20 starts on each engine, and 3 reverts of a 1 GiB
        // and a 4 GiB memory snapshot, each step's time from the worker's log. A start that is refused or does not run
        // fails the test with the machine's reason, and the others are still timed. Run with OSMATES_NETWORK_TIMING=1.
        @Test(.timeLimit(.minutes(90)))
        func timesStartsAndRestores() async throws {
            let environment = try #require(environment)
            guard Self.timesStarts, Self.condition == nil else { return }
            var steps: [String: [(milliseconds: Int, limit: Int?)]] = [:]
            func note(_ log: [Substring]) {
                for timed in Self.timedSteps(in: log) {
                    steps[timed.step, default: []].append((timed.milliseconds, timed.limit))
                }
            }

            let name = try makeLinux(in: environment)
            defer { environment.remove(name) }
            for _ in 0..<20 {
                note(
                    try await workerLog(of: name, within: Self.startBound, in: environment) {
                        try environment.run(environment.cli, "vm", "start", name)
                    } status: {
                        try environment.info(of: name).status
                    })
                environment.stop(named: name)
            }

            let (engine, work) = try await environment.makeFirmwareMachine(
                named: "nw-timed-engine", network: .nat(macAddress: .randomLocallyAdministered()))
            defer { try? FileManager.default.removeItem(at: work) }
            for _ in 0..<20 {
                note(
                    try await workerLog(of: engine.name, within: Self.startBound, in: environment) {
                        try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)
                    } status: {
                        try environment.status(of: engine)
                    })
                environment.stop(engine)
            }

            for memory in ["1G", "4G"] {
                let restored = try makeLinux(in: environment, memory: memory)
                defer { environment.remove(restored) }
                if let refusal = environment.failure(["vm", "start", restored, "--wait", "agent"]) {
                    Issue.record("\(restored) did not start: \(refusal)")
                    continue
                }
                try environment.run(environment.cli, "snapshot", "create", restored, "--name", "warm", "--memory")
                for _ in 0..<3 {
                    note(
                        try await workerLog(of: restored, within: .seconds(120), in: environment) {
                            try environment.run(environment.cli, "snapshot", "revert", restored, "warm")
                        } status: {
                            try environment.info(of: restored).status
                        })
                }
                environment.stop(named: restored)
            }

            for (step, times) in steps.sorted(by: { $0.key < $1.key }) {
                let sorted = times.map(\.milliseconds).sorted()
                print(
                    "timed \(step): \(sorted.count) times, median \(sorted[sorted.count / 2]) ms, longest \(sorted.last ?? 0) ms"
                )
                for time in times {
                    guard let limit = time.limit else { continue }
                    #expect(time.milliseconds * 4 <= limit, "\(step): \(time.milliseconds) ms, limit \(limit) ms")
                }
            }
            #expect(steps["create the network"]?.count ?? 0 >= 20, "\(steps.keys)")
            #expect(steps["framework start"]?.count ?? 0 >= 20, "\(steps.keys)")
            #expect(steps.keys.contains { $0.hasPrefix("framework restore") }, "\(steps.keys)")
        }

        // MARK: - Matrix rows

        // The script stops InternetSharing (SIGSTOP) once the marker appears. Each start fails within the bound with
        // the host's reason, on both engines and on a network osmatesd shares, and no machine runs in two workers. A
        // library machine starts without a network, from the person's button or the CLI. Once the script resumes the
        // service, a start has a network within `resumeBound`.
        @Test(.timeLimit(.minutes(30)))
        func failsWithTheReasonWhileTheSharingServiceHangs() async throws {
            let environment = try #require(environment)
            guard Self.condition == "sharing-hung", let marker = Self.marker else { return }
            let library = try makeLinux(in: environment)
            defer { environment.remove(library) }
            let framework = try environment.makeMachine(
                named: "nw-hung", network: .nat(macAddress: .randomLocallyAdministered()),
                display: DisplaySpec(width: 1024, height: 768))
            defer { environment.stop(framework.spec) }
            let (engine, work) = try await environment.makeFirmwareMachine(
                named: "nw-hung-engine", network: .nat(macAddress: .randomLocallyAdministered()))
            defer { try? FileManager.default.removeItem(at: work) }
            defer { environment.stop(engine) }
            let shared = try environment.makeMachine(
                named: "nw-hung-shared",
                network: .vmnet(
                    network: NetworkSpec(name: "nw-hung"), ownership: .daemon, macAddress: .randomLocallyAdministered())
            )
            defer { environment.stop(shared.spec) }

            FileManager.default.createFile(atPath: marker.path, contents: nil)
            try await Task.sleep(for: .seconds(2))
            try await failsWithinTheBound(framework.spec, in: environment) { try environment.start(framework) }
            try await failsWithinTheBound(engine, in: environment) {
                try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)
            }
            let problem = try await failsWithinTheBound(shared.spec, in: environment) {
                try environment.start(shared)
            }
            #expect(
                problem?.problem.description.contains("osmatesd made the network machines join") == true,
                "\(String(describing: problem))")

            let requested = ContinuousClock.now
            try environment.run(environment.cli, "vm", "start", library)
            let (status, took, _) = try await Self.waitWhileStarting(from: requested) {
                try environment.virtualMachines().first { $0.name == library }
            }
            print("Under a hung sharing service, \(library) ended \(status?.state.rawValue ?? "unknown") after \(took)")
            #expect(status?.state == .failed && status?.failure != nil, "\(String(describing: status))")
            #expect(took <= Self.startBound, "\(took)")
            try await startsWithoutNetworkFromTheLibrary(library, marker: marker, in: environment)

            FileManager.default.createFile(atPath: marker.path + ".resume", contents: nil)
            for machine in [framework, shared] {
                let requested = ContinuousClock.now
                try environment.start(machine)
                let line = try await environment.waitForConsole(
                    machine.spec, containing: "OSMATES-TEST-GUEST ready address=", timeout: Self.resumeBound)
                print(
                    "After the service went on, \(machine.spec.name): \(line ?? "no address") after \(ContinuousClock.now - requested)"
                )
                #expect(line != nil && line?.hasSuffix("=none") == false, "\(machine.spec.name)")
                environment.stop(machine.spec)
            }
        }

        // The script kills InternetSharing as the start begins; launchd starts it again. The start ends within the
        // bound, and the next starts, on the engine and on a network osmatesd shares, have their network.
        @Test(.timeLimit(.minutes(20)))
        func endsConnectedOrWithTheReasonWhenTheSharingServiceIsKilled() async throws {
            let environment = try #require(environment)
            guard Self.condition == "sharing-killed", let marker = Self.marker else { return }
            let name = try makeLinux(in: environment)
            defer { environment.remove(name) }
            let requested = ContinuousClock.now
            let start = try Self.run(environment.cli, ["vm", "start", name, "--wait", "agent"])
            FileManager.default.createFile(atPath: marker.path, contents: nil)
            let (status, took, _) = try await Self.waitWhileStarting(from: requested) {
                try environment.virtualMachines().first { $0.name == name }
            }
            start.waitUntilExit()
            print(
                "With InternetSharing killed at the start, \(name) was \(status?.state.rawValue ?? "unknown") after \(took): \(status?.detail ?? "")"
            )
            #expect(
                status?.state == .running || status?.failure?.code == "networkUnavailable",
                "\(String(describing: status))")
            #expect(took <= Self.startBound, "\(took)")
            _ = try? environment.run(environment.cli, "vm", "stop", name, "--force")
            try checkStart(of: name, in: environment)
            try await environment.stopsAndWaits(name)

            let (engine, work) = try await environment.makeFirmwareMachine(
                named: "nw-killed-engine", network: .nat(macAddress: .randomLocallyAdministered()))
            defer { try? FileManager.default.removeItem(at: work) }
            try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)
            #expect(
                try await environment.eventually(timeout: Self.startBound) {
                    try environment.status(of: engine)?.state == .running
                }, "\(String(describing: try? environment.status(of: engine)))")
            environment.stop(engine)

            let shared = try environment.makeMachine(
                named: "nw-killed-shared",
                network: .vmnet(
                    network: NetworkSpec(name: "nw-killed"), ownership: .daemon,
                    macAddress: .randomLocallyAdministered()))
            defer { environment.stop(shared.spec) }
            try environment.start(shared)
            let address = try await environment.guestAddress(of: shared.spec)
            #expect(address != nil && address != "none", "\(address ?? "nothing")")
        }

        // Started right after a restart with stealth mode off, the case of the 27.0.x bug in pfd: each machine runs
        // within the bound and connects, or fails within it with the host's reason.
        @Test(.timeLimit(.minutes(20)))
        func startsOrFailsWithTheReasonAfterARestart() async throws {
            let environment = try #require(environment)
            guard Self.condition == "stealth-off-after-restart" else { return }
            print("The Mac's firewall: \(Self.firewall(in: environment))")
            let name = try makeLinux(in: environment)
            defer { environment.remove(name) }
            try await startsOrFailsWithinTheBound(name, in: environment)
            if let windows = Self.windows {
                try await startsOrFailsWithinTheBound(windows, in: environment)
                return
            }
            let (engine, work) = try await environment.makeFirmwareMachine(
                named: "nw-restart-engine", network: .nat(macAddress: .randomLocallyAdministered()))
            defer { try? FileManager.default.removeItem(at: work) }
            defer { environment.stop(engine) }
            let requested = ContinuousClock.now
            try environment.run(environment.cli, "vm", "start", work.appending(path: "spec.json").path)
            let (status, took, _) = try await Self.waitWhileStarting(from: requested) {
                try environment.status(of: engine)
            }
            print("After the restart, \(engine.name) was \(status?.state.rawValue ?? "unknown") after \(took)")
            #expect(
                status?.state == .running || status?.failure?.code == "networkUnavailable",
                "\(String(describing: status))")
            #expect(took <= Self.startBound, "\(took)")
        }

        // A WireGuard bed from the script: split, split DNS or full, or the person's VPN. What a guest reaches is
        // recorded from both engines, through NAT and through a network whose external interface is the tunnel;
        // readiness names the tunnel when it warns, and so do `osmates run` and vm_run. The script records whether the
        // Mac itself reached the internet meanwhile. Since NAT follows the Mac's uplink, a full tunnel's guest on NAT
        // reaches the bed through it (ADR-0078 point 12, amended).
        @Test(.timeLimit(.minutes(40)))
        func recordsWhatAGuestReachesThroughATunnel() async throws {
            let environment = try #require(environment)
            guard let condition = Self.condition, condition.hasPrefix("tunnel-") || condition == "vpn" else { return }
            let name = try makeLinux(in: environment)
            defer { environment.remove(name) }
            try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            let readiness = try #require(try environment.info(of: name).agent?.readiness)
            print("\(condition): readiness \(readiness.network); clock \(readiness.clock)")
            switch condition {
            case "tunnel-split-dns":
                #expect(!readiness.network.warns, "\(readiness.network)")
            case "tunnel-full":
                #expect(readiness.network == .connected, "\(readiness.network)")
            case "vpn":
                switch readiness.network {
                case .tunnelUnchecked(let interface): #expect(interface.hasPrefix("utun"))
                case .connected: break
                default: Issue.record("\(readiness.network)")
                }
            default:
                break
            }
            for probe in Self.linuxProbes {
                let output = (try? environment.guestOutput(name, ["sh", "-c", probe])) ?? "failed"
                print("\(condition) through NAT on Virtualization.framework: \(output)")
                if condition == "tunnel-full", probe == Self.linuxProbes.first {
                    #expect(output.contains("10.99.0.1:5300 reached"), "\(output)")
                }
            }
            try forceStop(name, in: environment)
            try checksRunWarnings(from: name, as: readiness.network, condition: condition, in: environment)

            if let windows = Self.windows {
                try environment.run(environment.cli, "vm", "start", windows, "--wait", "agent")
                defer { _ = try? environment.run(environment.cli, "vm", "stop", windows, "--force") }
                for probe in Self.windowsProbes {
                    let output =
                        (try? environment.guestOutput(windows, ["powershell.exe", "-NoProfile", "-Command", probe]))
                    print("\(condition) through NAT on the engine (\(windows)): \(probe): \(output ?? "failed")")
                }
            }

            var networks: [(label: String, attachment: NetworkAttachment)] = [
                ("NAT", .nat(macAddress: .randomLocallyAdministered()))
            ]
            if let tunnel = Self.tunnel {
                networks.append(
                    (
                        "a network on \(tunnel)",
                        .vmnet(
                            network: NetworkSpec(name: "nw-tunnel", externalInterface: tunnel), ownership: .worker,
                            macAddress: .randomLocallyAdministered())
                    ))
            }
            for (label, attachment) in networks {
                do {
                    let guest = try environment.makeMachine(
                        named: "nw-tunnel-guest", network: attachment,
                        kernelOptions: "osmates.peer=10.99.0.1 osmates.probe=10.99.0.1:5300 osmates.lookup=bed.test")
                    defer { environment.stop(guest.spec) }
                    try environment.start(guest)
                    let address = try await environment.guestAddress(of: guest.spec)
                    var lines: [String] = []
                    for marker in ["peer=", "probe=", "lookup="] {
                        lines.append(
                            try await environment.waitForConsole(guest.spec, containing: "OSMATES-TEST-GUEST \(marker)")
                                ?? "no \(marker)")
                    }
                    print(
                        "\(condition) through \(label) on Virtualization.framework: address \(address ?? "none"); \(lines)"
                    )
                }
                do {
                    let (engine, files) = try await environment.startEngineLinux(
                        named: "nw-tunnel-engine", running: Self.serialProbe, network: attachment)
                    defer { for file in files { try? FileManager.default.removeItem(at: file) } }
                    defer { environment.stop(engine) }
                    let finished = try await environment.eventually(timeout: .seconds(300)) {
                        environment.console(of: engine).contains("NWPROBE-END")
                    }
                    let report = environment.console(of: engine).components(separatedBy: "NWPROBE-BEGIN").last ?? ""
                    print("\(condition) through \(label) on the engine: \(finished ? report : "no report")")
                }
            }
        }

        // MARK: - Steps

        // From the guest's agent, through its name servers; nothing is asserted.
        private static let linuxProbes = [
            "nc -z -w 3 10.99.0.1 5300 && echo 10.99.0.1:5300 reached || echo 10.99.0.1:5300 not-reached",
            "ping -c 1 -W 3 -M do -s 1472 10.99.0.1 > /dev/null && echo mtu-1500 || echo no-mtu-1500",
            "ping -c 1 -W 3 -M do -s 1252 10.99.0.1 > /dev/null && echo mtu-1280 || echo no-mtu-1280",
            "getent hosts bed.test || echo no-bed.test",
            "echo mtu $(cat /sys/class/net/$(ip -4 route show default | awk '{print $5; exit}')/mtu)",
        ]

        private static let windowsProbes = [
            "(Test-NetConnection 10.99.0.1 -Port 5300 -WarningAction SilentlyContinue).TcpTestSucceeded",
            "ping -n 1 -w 3000 -f -l 1472 10.99.0.1",
            "ping -n 1 -w 3000 -f -l 1252 10.99.0.1",
            "(Resolve-DnsName bed.test -ErrorAction SilentlyContinue).IPAddress",
        ]

        // Run by cloud-init once the engine's guest has its network; its lines go to the serial console.
        private static let serialProbe = """
            {
            echo NWPROBE-BEGIN
            ip -br -4 addr
            \(linuxProbes.joined(separator: "\n"))
            echo NWPROBE-END
            } 2>&1 | while IFS= read -r line; do printf '%s\\n' "$line" > /dev/ttyAMA0; done
            """

        private func makeLinux(in environment: IntegrationEnvironment, memory: String = "2G") throws -> String {
            let name = "nw-\(UUID().uuidString.prefix(8).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--image", "debian-13", "--memory", memory, "--disk", "8G",
                timeout: .seconds(1800))
            return name
        }

        private func checkStart(of name: String, in environment: IntegrationEnvironment) throws {
            let requested = ContinuousClock.now
            let mark = try environment.lastEvent(of: name)
            let output = try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
            print("\(name) started in \(ContinuousClock.now - requested):\n\(output)")
            #expect(output.contains("Network: connected"), "\(output)")
            #expect(output.contains("Clock: set;"), "\(output)")
            let events = try environment.events(of: name, after: mark)
            #expect(events.filter { $0.contains("the guest's network: connected") }.count == 1, "\(events)")
            #expect(events.filter { $0.contains("the guest's clock was set") }.count == 1, "\(events)")
            let log = try environment.workerLog(of: name, since: .now.addingTimeInterval(-600))
            for timed in Self.timedSteps(in: log) {
                print("\(name): \(timed.step) in \(timed.milliseconds) ms")
            }
        }

        private func startWithoutNetwork(_ name: String, in environment: IntegrationEnvironment) throws {
            let started = ContinuousClock.now
            try environment.run(environment.cli, "vm", "start", name, "--no-network", "--wait", "agent")
            print("Without a network, the agent of \(name) answered \(ContinuousClock.now - started) after the start.")
            #expect(try environment.info(of: name).agent?.readiness?.network == .off)
        }

        // The person presses Start Without Network beside the failed machine, as the script asks them to, or the
        // test starts it so from the CLI when they skip it.
        private func startsWithoutNetworkFromTheLibrary(
            _ name: String, marker: URL, in environment: IntegrationEnvironment
        ) async throws {
            try Data(name.utf8).write(to: URL(filePath: marker.path + ".library"))
            let pressed = URL(filePath: marker.path + ".pressed")
            let skipped = URL(filePath: marker.path + ".skipped")
            _ = try await environment.eventually(timeout: .seconds(600)) {
                FileManager.default.fileExists(atPath: pressed.path)
                    || FileManager.default.fileExists(atPath: skipped.path)
            }
            if FileManager.default.fileExists(atPath: pressed.path) {
                #expect(
                    try await environment.eventually(timeout: .seconds(180)) {
                        try environment.info(of: name).agent?.readiness?.network == .off
                    }, "Start Without Network did not start \(name) without its network")
            } else {
                try startWithoutNetwork(name, in: environment)
            }
            try forceStop(name, in: environment)
        }

        // `start` requests it; the machine ends failed with an unanswered network within the bound, and never runs in
        // two workers.
        @discardableResult
        private func failsWithinTheBound(
            _ spec: VirtualMachineSpec, in environment: IntegrationEnvironment, start: () throws -> Void
        ) async throws -> Explanation? {
            let requested = ContinuousClock.now
            try start()
            let (status, took, workers) = try await Self.waitWhileStarting(
                from: requested, workers: { environment.workers(of: spec.id).count },
                status: { try environment.status(of: spec) })
            print(
                "Under a hung sharing service, \(spec.name) ended \(status?.state.rawValue ?? "unknown") after \(took): \(status?.detail ?? "")"
            )
            #expect(
                status?.state == .failed && status?.failure?.code == "networkUnavailable",
                "\(String(describing: status))")
            #expect(took <= Self.startBound, "\(took)")
            #expect(workers.allSatisfy { $0 <= 1 }, "\(workers)")
            #expect(status?.detail?.hasPrefix("The network could not start") == true, "\(status?.detail ?? "")")
            // A sharing service that does not answer, not a refusal or a disconnect.
            let unanswered = [
                "did not answer within", "did not finish starting within", "has not answered an earlier request",
            ]
            let problem = status?.failure?.problem.description ?? ""
            #expect(unanswered.contains { problem.contains($0) }, "\(problem)")
            return status?.failure
        }

        // A library machine or a clone, by name: running within the bound and then connected, or failed within it
        // with the host's reason.
        private func startsOrFailsWithinTheBound(_ name: String, in environment: IntegrationEnvironment) async throws {
            let requested = ContinuousClock.now
            try environment.run(environment.cli, "vm", "start", name)
            let (status, took, _) = try await Self.waitWhileStarting(from: requested) {
                try environment.virtualMachines().first { $0.name == name }
            }
            print("\(name) was \(status?.state.rawValue ?? "unknown") after \(took): \(status?.detail ?? "")")
            #expect(took <= Self.startBound, "\(took)")
            switch status?.state {
            case .running?:
                let checked = try await environment.eventually(timeout: .seconds(300)) {
                    try environment.info(of: name).agent?.readiness != nil
                }
                let readiness = try environment.info(of: name).agent?.readiness
                print("\(name): readiness \(readiness.map { "\($0.network); clock \($0.clock)" } ?? "none")")
                #expect(checked && readiness?.network == .connected, "\(String(describing: readiness))")
                try forceStop(name, in: environment)
            case .failed?:
                #expect(status?.failure?.code == "networkUnavailable", "\(String(describing: status))")
            default:
                Issue.record("\(String(describing: status))")
            }
        }

        // `osmates run` and vm_run, each on a clone of the stopped machine in the same row, warn exactly when its own
        // start's network did: one Warning line on standard error, and vm_run's text first with `network` in its
        // structured content.
        private func checksRunWarnings(
            from source: String, as network: GuestNetwork, condition: String, in environment: IntegrationEnvironment
        ) throws {
            let run = try IntegrationEnvironment.finished(environment.cli, ["run", source, "--", "true"])
            let warnings = run.errors.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("Warning: ") }
            print("\(condition): osmates run's warning: \(warnings.first.map(String.init) ?? "none")")
            #expect(run.worked, "\(run.errors)")
            #expect(warnings.count <= 1, "\(warnings)")
            #expect(
                warnings.contains { $0.hasPrefix("Warning: the guest's network: ") } == network.warns,
                "\(network): \(warnings)")

            try environment.allowAgentsToMakeMachines()
            let session = try MCPSession(environment: environment, machine: source)
            defer { session.close() }
            var result = try session.call("vm_run", ["source": source, "argv": ["true"], "wait_seconds": 30])
            let deadline = ContinuousClock.now + .seconds(600)
            while let content = result["structuredContent"] as? [String: Any], content["state"] as? String == "running",
                let job = content["job"] as? String, ContinuousClock.now < deadline
            {
                result = try session.call("job_status", ["job": job, "wait_seconds": 30])
            }
            let text = MCPSession.text(of: result)
            let content = try #require(result["structuredContent"] as? [String: Any], "\(text)")
            let reported = try #require(content["network"], "\(content)")
            let ran = try JSONDecoder().decode(
                GuestNetwork.self, from: JSONSerialization.data(withJSONObject: reported))
            print("\(condition): vm_run's network: \(ran); \(text)")
            #expect(ran.warns == network.warns, "\(network), vm_run's \(ran)")
            #expect(text.hasPrefix("Warning: the guest's network: ") == ran.warns, "\(text)")
        }

        private func forceStop(_ name: String, in environment: IntegrationEnvironment) throws {
            try environment.run(environment.cli, "vm", "stop", name, "--force")
        }

        // vm logs reads a worker only while its machine runs.
        private func workerLog(
            of name: String, within bound: Duration, in environment: IntegrationEnvironment,
            start: () throws -> Void, status: () throws -> VirtualMachineStatus?
        ) async throws -> [Substring] {
            func described() -> String {
                (try? status()).map { "\($0.state.rawValue): \($0.detail ?? "no detail")" } ?? "not listed"
            }
            let since = Date.now
            do {
                try start()
            } catch {
                Issue.record("\(name) was refused: \(error)")
                return []
            }
            guard try await environment.eventually(timeout: bound, { try status()?.state == .running }) else {
                Issue.record("\(name) did not run: \(described())")
                return []
            }
            do {
                return try environment.workerLog(of: name, since: since)
            } catch {
                Issue.record("\(name)'s worker log was not read: \(error); \(described())")
                return []
            }
        }

        private func addresses(of name: String, in environment: IntegrationEnvironment) throws -> [String] {
            (try environment.info(of: name).agent?.guest?.addresses ?? []).map(\.address).filter {
                IPv4Address($0) != nil
            }
        }

        // Polls until the machine leaves `starting`, at most the bound and 5 s more, with the workers it runs in.
        private static func waitWhileStarting(
            from requested: ContinuousClock.Instant, workers: () -> Int = { 0 },
            status: () throws -> VirtualMachineStatus?
        ) async throws -> (status: VirtualMachineStatus?, took: Duration, workers: [Int]) {
            var counts: [Int] = []
            var current: VirtualMachineStatus?
            while ContinuousClock.now - requested < startBound + .seconds(5) {
                current = try status()
                counts.append(workers())
                if let state = current?.state, state != .starting { break }
                try await Task.sleep(for: .milliseconds(500))
            }
            return (current, ContinuousClock.now - requested, counts)
        }

        // The worker's lines with a step's time and ADR-0078's limit for it, in milliseconds: vmnet's calls, the
        // framework's start, and its restore, whose limit grows with the saved state.
        static func timedSteps(in log: [Substring]) -> [(step: String, milliseconds: Int, limit: Int?)] {
            log.compactMap { line in
                if let match = line.firstMatch(of: /vmnet answered: (.+) in (\d+) ms/), let time = Int(match.2) {
                    let step = String(match.1)
                    let limit: Int? =
                        switch step {
                        case "create the network", "rebuild the network from its serialisation",
                            "start an interface on the network":
                            8000
                        case "stop an interface": 5000
                        default: nil
                        }
                    return (step, time, limit)
                }
                if let match = line.firstMatch(of: /The framework started .+ in (\d+) ms/), let time = Int(match.1) {
                    return ("framework start", time, 15_000)
                }
                if let match = line.firstMatch(of: /The framework restored .+ from (\d+) MiB in (\d+) ms/),
                    let size = Int(match.1), let time = Int(match.2)
                {
                    return ("framework restore of \((size + 512) >> 10) GiB", time, 15_000 + 15_000 * size / 1024)
                }
                return nil
            }
        }

        private static func firewall(in environment: IntegrationEnvironment) -> String {
            (try? environment.run(
                URL(filePath: "/usr/libexec/ApplicationFirewall/socketfilterfw"), "--getglobalstate", "--getstealthmode"
            ))?.split(whereSeparator: \.isNewline).joined(separator: "; ") ?? "unread"
        }

        private static func network(of address: String) -> String {
            address.split(separator: ".").prefix(3).joined(separator: ".")
        }

        private static func run(_ executable: URL, _ arguments: [String]) throws -> Process {
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            return process
        }
    }
}

extension JSONDecoder {
    fileprivate static var iso8601: JSONDecoder {
        let decoder = PublishedJSON.decoder()
        return decoder
    }
}
