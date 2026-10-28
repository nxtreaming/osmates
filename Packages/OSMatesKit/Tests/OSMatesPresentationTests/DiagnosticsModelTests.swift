import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// Help > Collect Diagnostics…'s sheet: the parts, the steps, the saved file (ADR-0100 point 14).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct DiagnosticsModelTests {
    nonisolated static let date = Date(timeIntervalSince1970: 1_793_170_992)
    nonisolated static let zone = TimeZone(identifier: "Asia/Ho_Chi_Minh") ?? .gmt

    let store = FakeMachineStore()
    let control = FakeMachineControl()
    let logs = FakeSystemLog()
    let supervisor: VirtualMachineSupervisor
    let service: TracedService
    let written = Locked<[Written]>([])

    struct Written: Sendable {
        var url: URL
        var data: Data
    }

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(running: [7]), processIdentifier: 1,
            version: "1")
        service = TracedService(supervisor)
    }

    func model(machine: String? = "dev", answer: Duration = .seconds(2)) -> DiagnosticsModel {
        let collector = DiagnosticsCollector(
            service: service, jobs: FakeJobList(), audit: FakeAuditService(), daemonLog: FakeDaemonLog(), log: logs,
            reports: FakeDiagnosticReports(), host: FakeHostFacts(),
            app: AppFacts(build: nil, path: "/Applications/OSMates.app", channel: nil, agents: []),
            bounds: DiagnosticsCollector.Bounds(answer: answer, log: .seconds(5), agent: .milliseconds(200)))
        let written = written
        return DiagnosticsModel(
            collector: collector, machine: machine,
            write: { url, data in written.withLock { $0.append(Written(url: url, data: data)) } },
            now: { Self.date }, timeZone: { Self.zone })
    }

    func machines(running: Bool) async throws {
        let dev = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        if running {
            _ = try await supervisor.startMachine(named: "dev")
            _ = try await supervisor.checkIn(dev.id, worker: 7, control: control)
            try await supervisor.report(.running, detail: nil, for: dev.id)
        }
    }

    @Test func startsWithTheStandardChoices() async throws {
        try await machines(running: true)
        let model = model()
        await model.load()
        #expect(model.window == .seconds(24 * 3600) && model.hidesPersonalDetails)
        #expect(model.parts == Set(DiagnosticsPart.allCases).subtracting([.audit]))
        #expect(model.machine == "dev" && model.isOn(.guest) && !model.isOn(.audit))
        #expect(model.plan?.machines.map(\.name) == ["dev"] && model.canSave)
    }

    @Test func turnsTheGuestOffForAStoppedMachine() async throws {
        try await machines(running: false)
        let model = model()
        await model.load()
        #expect(!model.isAvailable(.guest) && !model.isOn(.guest))
        await model.choose(machine: nil)
        #expect(model.machine == nil && model.plan?.row(.guest)?.reason == "choose a machine that runs")
    }

    @Test func savesWithTheRequestsDateAndZone() async throws {
        try await machines(running: true)
        let model = model()
        await model.load()
        #expect(model.prepareSave() == "OSMates-Diagnostics-2026-10-28-140312.zip")
        let url = URL(filePath: "/tmp/OSMates-Diagnostics-2026-10-28-140312.zip")
        await model.save(to: url)
        guard case .saved(let saved, let bytes) = model.phase else {
            Issue.record("\(model.phase)")
            return
        }
        let writes = written.withLock { $0 }
        #expect(saved == url && writes.count == 1 && writes.first?.data.count == bytes)
        let zip = try ZipReader(try #require(writes.first?.data))
        #expect(zip.entries.first?.name == "OSMates-Diagnostics-2026-10-28-140312/manifest.json")
    }

    @Test func cancelsWithoutWriting() async throws {
        try await machines(running: true)
        logs.script = .hangs
        let model = model()
        await model.load()
        let saving = Task { await model.save(to: URL(filePath: "/tmp/never.zip")) }
        while model.phase == .choosing || model.phase == .collecting(.askingDaemon) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.phase == .collecting(.readingLog))
        model.cancel()
        await saving.value
        #expect(model.phase == .choosing && written.withLock { $0.isEmpty })
    }

    @Test func saysWhatAnOsmatesdThatDoesNotAnswerLeavesOut() async throws {
        try await machines(running: true)
        service.statusScript = .hangs
        let model = model(answer: .milliseconds(200))
        await model.load()
        let plan = try #require(model.plan)
        #expect(!plan.namesKnown && plan.machines.isEmpty && model.machine == nil)
        #expect(plan.row(.machines)?.reason == "osmatesd does not answer")
        #expect(!model.isOn(.machines) && model.isOn(.reports))
    }
}
