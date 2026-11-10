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
    let synced = GuestClock.synced(offset: .milliseconds(3))

    struct TestFailure: Error {}

    init() {
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        toolbox = VirtualMachineToolbox(
            service: supervisor,
            jobs: JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem()),
            recognizer: FakeTextRecognizer(), openFile: { _ in throw TestFailure() },
            openSource: { _ in throw TestFailure() })
    }

    @Test func vmStartTakesNetwork() throws {
        let start = try #require(VirtualMachineToolbox.allTools.first { $0.name == "vm_start" })
        #expect(start.inputSchema["properties"]?["network"]?["type"] == "boolean")
        let request = try toolbox.startRequest(["name": "dev", "network": false])
        // An agent's macOS start waits in line unless it asks to be refused (ADR-0104).
        #expect(
            request
                == .startMachine(
                    name: "dev", readiness: .running, options: StartOptions(withoutNetwork: true, queue: true)))
        #expect(
            try toolbox.startRequest(["name": "dev"])
                == .startMachine(name: "dev", readiness: .running, options: StartOptions(queue: true)))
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
            clone: "dev-run-1", machine: VirtualMachineID(), exit: GuestProcessState(isRunning: false, exitCode: 0),
            copiedOut: [],
            readiness: readiness)
        let rendered = try await toolbox.render(
            JobStatus(
                id: JobID(), kind: .run, summary: "Run true in a clone of dev", machine: "dev", state: .succeeded,
                result: .run(result)))
        ToolResultCheck.check(rendered, tool: "vm_run")
        return rendered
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

    // A host-only guest with an address reaches what its network does, which is no failure (ADR-0148).
    @Test func hostOnlyDoesNotWarn() async throws {
        let hostOnly = GuestReadiness(network: .hostOnly(network: "lab"), clock: synced)
        let result = try await run(hostOnly)
        let text = result.content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined()
        #expect(!text.contains("Warning:"), "\(text)")
        #expect(result.structuredContent?["network"]?["hostOnly"]?["network"] == "lab")

        let info = MachineInfo(
            status: status, agent: GuestAgentStatus(guest: FakeGuestAgent.info, readiness: hostOnly))
        #expect(
            VirtualMachineToolbox.describe(info).description.contains(
                "Network: host-only on lab: reaches this Mac and the machines on that network, not the internet."))
    }

    // The warning first, then the workspace's report with its count outside marks, then the program, then the patch
    // (ADR-0102).
    @Test func aRunPutsTheWorkspaceReportBeforeTheOutput() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "run-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let patch = folder.appending(path: "a.patch")
        try Data("diff --git a/.git/hooks/pre-commit b/.git/hooks/pre-commit\n".utf8).write(to: patch)
        let report = WorkspaceReport(
            modified: 1,
            returnPaths: [WorkspaceReport.ReturnPath(path: ".git/hooks/pre-commit", group: .hooks, change: .modified)])
        let diff = WorkspaceDiffResult(
            patchPath: patch.path(percentEncoded: false), patchBytes: 58,
            reportPath: folder.appending(path: "a.json").path(percentEncoded: false), report: report)
        let result = RunResult(
            clone: "dev-run-1", machine: VirtualMachineID(), exit: GuestProcessState(isRunning: false, exitCode: 0),
            copiedOut: [],
            readiness: GuestReadiness(network: .noDNS(reason: "x"), clock: synced), workspace: diff)
        let rendered = try await toolbox.render(
            JobStatus(
                id: JobID(), kind: .run, summary: "Run true in a clone of dev", machine: "dev", state: .succeeded,
                result: .run(result)))

        let texts = rendered.content.compactMap { if case .text(let text) = $0 { text } else { nil } }
        #expect(texts.count == 5, "\(texts)")
        #expect(texts.first?.hasPrefix("Warning:") == true)
        #expect(texts.dropFirst().first?.contains("1 return path changed") == true)
        #expect(texts.dropFirst().first?.contains("<guest-data>.git/hooks/pre-commit</guest-data>") == true)
        #expect(texts.dropFirst(2).first?.hasPrefix("Run true in a clone of dev: it exited with status 0.") == true)
        #expect(texts.dropFirst(3).first?.hasPrefix("<guest-data source=\"patch\"") == true)
        #expect(rendered.structuredContent?["workspace"]?["patch"]?["shown"] == 58)
    }
}
