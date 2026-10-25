import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesMCP

// ADR-0078: vm_start takes `network`, and starts and runs say what the worker found of the guest's network and clock.
@Suite(.timeLimit(.minutes(1))) struct NetworkReadinessRenderingTests {
    let toolbox: VirtualMachineToolbox
    let status = VirtualMachineStatus(id: VirtualMachineID(), name: "dev", state: .running)
    let synced = GuestClock.synced(offsetMilliseconds: 3)

    struct TestFailure: Error {}

    init() {
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        toolbox = VirtualMachineToolbox(
            service: supervisor,
            jobs: JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem()),
            recognizer: FakeTextRecognizer(), session: 1, openFile: { _ in throw TestFailure() })
    }

    @Test func vmStartTakesNetwork() throws {
        let start = try #require(VirtualMachineToolbox.allTools.first { $0.name == "vm_start" })
        #expect(start.inputSchema["properties"]?["network"]?["type"] == "boolean")
        let request = try toolbox.startRequest(["name": "dev", "network": false])
        #expect(request == .startMachine(name: "dev", readiness: .running, options: StartOptions(withoutNetwork: true)))
        #expect(
            try toolbox.startRequest(["name": "dev"])
                == .startMachine(name: "dev", readiness: .running, options: StartOptions()))
    }

    @Test func aStartSaysWhatWarnsAndCarriesTheReadiness() throws {
        let isolated = GuestReadiness(network: .isolated(reason: "x"), clock: synced)
        let result = VirtualMachineToolbox.render(
            .started(status, guest: FakeGuestAgent.info, readiness: isolated), of: "dev")
        let text = result.content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
        #expect(text.contains("Network: no internet: x."))
        #expect(!text.contains("Clock:"))
        #expect(result.structuredContent?["readiness"]?["network"] != nil)

        let connected = VirtualMachineToolbox.render(
            .started(status, guest: FakeGuestAgent.info, readiness: GuestReadiness(network: .connected, clock: synced)),
            of: "dev")
        let quiet = connected.content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
        #expect(!quiet.contains("Network:"))
    }

    func run(_ readiness: GuestReadiness?) async throws -> MCPToolResult {
        let result = RunResult(
            clone: "dev-run-1", exit: GuestProcessState(isRunning: false, exitCode: 0), copiedOut: [],
            readiness: readiness)
        return try await toolbox.render(
            JobStatus(
                id: JobID(), kind: .run, summary: "Run true in a clone of dev", machine: "dev", state: .succeeded,
                result: .run(result)))
    }

    @Test func aRunWarnsFirstWhenTheCloneHadNoInternet() async throws {
        let warned = try await run(GuestReadiness(network: .noDNS(reason: "x"), clock: synced))
        guard case .text(let first)? = warned.content.first else {
            Issue.record("\(warned)")
            return
        }
        #expect(first.hasPrefix("Warning: the guest's network: no name service: x"))
        #expect(warned.structuredContent?["network"] != nil && warned.structuredContent?["clock"] != nil)

        let quiet = try await run(GuestReadiness(network: .connected, clock: synced))
        guard case .text(let text)? = quiet.content.first else {
            Issue.record("\(quiet)")
            return
        }
        #expect(!text.hasPrefix("Warning"))
    }
}
