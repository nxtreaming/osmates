import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// vm_egress narrows, vm_info says the path, vm_logs reads the egress log (ADR-0086 decision 15).
@Suite(.timeLimit(.minutes(1))) struct EgressToolTests {
    let control = FakeMachineControl()
    let harness: Harness

    init() {
        harness = Harness(control: control)
    }

    func startMachine() async throws {
        var spec = VirtualMachineSpec(
            name: "alpine", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: "")),
            network: .nat(macAddress: .randomLocallyAdministered()))
        spec.id = VirtualMachineID()
        _ = try await harness.supervisor.start(spec)
        _ = try await harness.supervisor.checkIn(spec.id, worker: 7, control: control)
        try await harness.supervisor.report(.running, detail: nil, for: spec.id)
    }

    func startLibraryMachine() async throws {
        let machine = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        _ = try await harness.supervisor.startMachine(named: "dev")
        _ = try await harness.supervisor.checkIn(machine.id, worker: 99, control: control)
        try await harness.supervisor.report(.running, detail: nil, for: machine.id)
    }

    func text(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    @Test func egressToolNarrows() async throws {
        try await startMachine()
        let result = try await harness.callTool("vm_egress", ["vm": "alpine", "mode": "blocked"])
        #expect(result["isError"] != true)
        #expect(control.appliedEgress == [.blocked])
        #expect(result["structuredContent"]?["egress"]?["policy"]?["mode"] == "blocked")
        ToolResultCheck.check(result, tool: "vm_egress")
    }

    @Test func egressToolRefusesToWidenNamingThePerson() async throws {
        try await startMachine()
        let result = try await harness.callTool("vm_egress", ["vm": "alpine", "mode": "open"])
        #expect(result["isError"] == true)
        #expect(text(result).contains("person"))
        #expect(control.appliedEgress.isEmpty)
    }

    @Test func egressResultSaysTheNetworkIsOffUntilARestart() async throws {
        try await startLibraryMachine()
        let result = try await harness.callTool("vm_egress", ["vm": "dev", "mode": "allowlist"])
        #expect(text(result).contains("vm_stop, then vm_start restarts it"))
        #expect(result["structuredContent"]?["egress"]?["restartNeeded"] == true)
    }

    @Test func infoShowsPolicyPathAndCounts() async throws {
        try await startMachine()
        let result = try await harness.callTool("vm_info", ["vm": "alpine"])
        #expect(
            text(result).contains("Network access: Open, outside OSMates' filter, on Virtualization.framework's NAT."))
        #expect(text(result).contains("::1"))
    }

    // A direct run on a shared network takes the network's attachment, not the framework's NAT, and reaches the
    // network's other machines without OSMates.
    @Test func aDirectRunOnASharedNetworkNamesIt() async throws {
        try await startMachine()
        control.egressRun = EgressStatus(
            policy: .open, path: .direct, run: .direct, pathFollowsPolicy: true, sharedNetwork: "lab")
        let info = try await harness.callTool("vm_info", ["vm": "alpine"])
        let egress = try await harness.callTool("vm_egress", ["vm": "alpine"])

        for result in [info, egress] {
            #expect(text(result).contains("Network access: Open, outside OSMates' filter, on the network lab."))
            #expect(text(result).contains("it reaches the other machines on lab directly"), "\(text(result))")
            #expect(!text(result).contains("NAT"), "\(text(result))")
        }
        #expect(egress["structuredContent"]?["egress"]?["sharedNetwork"] == "lab")
    }

    @Test func egressDescribesAFilteredRunsCounts() {
        let status = EgressStatus(
            policy: EgressPolicy(mode: .allowlist, rules: [try! EgressRule("example.com")]), path: .filtered,
            run: .filtered, allowed: 3, refused: 2,
            lastRefusal: EgressBlock(destination: "example.org", port: 443, transport: .tcp, reason: .noRule))
        let lines = VirtualMachineToolbox.describe(status, machine: "dev", restart: .agent).map(\.description)
        #expect(lines.contains("Allowed: example.com."))
        #expect(lines.contains { $0.contains("allowed 3 and refused 2") && $0.contains("example.org:443") })
    }

    @Test func logsReadEgressByNameOrId() throws {
        let tool = try #require(VirtualMachineToolbox.allTools.first { $0.name == "vm_logs" })
        #expect(tool.description.contains("egress"))
        #expect(tool.description.contains("identifier"))
    }

    @Test func cloneOffersOnlyANarrowerMode() throws {
        let tool = try #require(VirtualMachineToolbox.allTools.first { $0.name == "vm_clone" })
        let modes = tool.inputSchema["properties"]?["egress_mode"]?["enum"]?.arrayValue?.compactMap(\.stringValue)
        #expect(modes == ["allowlist", "blocked"])
    }

    // An agent sandbox's network is never open, and its result says what of the source's it left out, which only the
    // person adds back (ADR-0082 point 12).
    @Test func aSandboxSaysItsNetworkAndWhatItLeftOut() async throws {
        _ = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let rules = [try EgressRule("github.com"), try EgressRule("tcp host:5432")]
        _ = try await harness.supervisor.change(
            .egress(.replace(EgressPolicy(mode: .allowlist, rules: rules))), of: "dev")

        let result = try await harness.callTool(
            "vm_clone", ["source": "dev", "name": "sbx", "preset": "agent-sandbox"])

        #expect(result["isError"] != true)
        let said = text(result)
        #expect(said.contains("Agent sandbox: ephemeral, no shares, the clipboard off"))
        #expect(said.contains("Its network access: allowlist: github.com."))
        #expect(said.contains("Left out of dev's rules, as they reach this Mac or a local network: tcp host:5432."))
        #expect(said.contains("Only the person adds one back."))
        #expect(result["structuredContent"]?["egress"]?["mode"] == "allowlist")
        ToolResultCheck.check(result, tool: "vm_clone")
    }

    // egress_mode narrows the sandbox's own rules, not the open source's none.
    @Test func aSandboxsModeKeepsThePresetsRules() async throws {
        _ = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))

        let result = try await harness.callTool(
            "vm_clone", ["source": "dev", "name": "sbx", "preset": "agent-sandbox", "egress_mode": "blocked"])

        #expect(result["isError"] != true)
        let rules = result["structuredContent"]?["egress"]?["rules"]?.arrayValue?.compactMap(\.stringValue)
        #expect(result["structuredContent"]?["egress"]?["mode"] == "blocked")
        #expect(rules == ["preset:packages", "preset:github", "preset:models"])
        #expect(!text(result).contains("Left out"))
    }

    @Test func egressIsInTheOperatorAndFullProfiles() {
        #expect(VirtualMachineToolbox.allows(.operator, "vm_egress"))
        #expect(VirtualMachineToolbox.allows(.full, "vm_egress"))
        #expect(!VirtualMachineToolbox.allows(.readOnly, "vm_egress"))
    }

    // By the run's path and mode, or a stopped machine's next start (ADR-0153 point 11).
    @Test func saysWhatTheGuestReachesOfTheMac() {
        func lines(_ status: EgressStatus) -> [String] {
            VirtualMachineToolbox.describe(status, machine: "dev", restart: .commandLine).map(\.description)
        }
        let host = EgressPolicy(mode: .allowlist, rules: [try! EgressRule("tcp host:5432")])
        let names = EgressPolicy(mode: .allowlist, rules: [try! EgressRule("example.com")])
        let filtered: [(EgressPolicy, String)] = [
            (.open, MacReach.allButLoopback.sentence), (host, MacReach.onlyHostRules.sentence),
            (names, MacReach.none.sentence), (.blocked, MacReach.none.sentence),
        ]
        for (policy, sentence) in filtered {
            let status = EgressStatus(policy: policy, path: .filtered, run: .filtered)
            #expect(lines(status).contains(sentence), "\(policy)")
            #expect(!lines(status).contains { $0.hasPrefix("After a restart:") })
        }
        let direct = lines(EgressStatus(policy: .open, path: .direct, run: .direct, pathFollowsPolicy: true))
        #expect(direct.contains(MacReach.kernel.sentence))
        #expect(lines(EgressStatus(policy: .blocked, path: .direct, run: .detached)).contains(MacReach.none.sentence))
        let setOpen = lines(EgressStatus(policy: .open, path: .filtered, run: .filtered, pathFollowsPolicy: true))
        #expect(setOpen.contains(MacReach.allButLoopback.sentence))
        #expect(setOpen.contains("After a restart: " + MacReach.kernel.sentence))
        let stopped = lines(EgressStatus(policy: .open, pathFollowsPolicy: true))
        #expect(stopped.contains("When it starts: " + MacReach.kernel.sentence))
        let stoppedEngine = lines(EgressStatus(policy: .open, pathFollowsPolicy: false))
        #expect(stoppedEngine.contains("When it starts: " + MacReach.allButLoopback.sentence))
    }
}
