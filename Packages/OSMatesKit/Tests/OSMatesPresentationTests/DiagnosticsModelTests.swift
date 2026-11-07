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

    func model(
        machine: String? = "dev", answer: Duration = .seconds(2),
        write: (@Sendable (URL, Data) throws -> Void)? = nil
    ) -> DiagnosticsModel {
        let collector = DiagnosticsCollector(
            service: service, jobs: FakeJobList(), audit: FakeAuditService(), daemonLog: FakeDaemonLog(), log: logs,
            reports: FakeDiagnosticReports(), host: FakeHostFacts(),
            app: AppFacts(build: nil, path: "/Applications/OSMates.app", channel: nil, agents: []),
            bounds: DiagnosticsCollector.Bounds(answer: answer, log: .seconds(5), agent: .milliseconds(200)))
        let written = written
        return DiagnosticsModel(
            collector: collector, selecting: machine,
            write: write ?? { url, data in written.withLock { $0.append(Written(url: url, data: data)) } },
            now: { Self.date }, timeZone: { Self.zone })
    }

    @discardableResult
    func machines(running: Bool) async throws -> MachineConfiguration {
        let dev = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        if running {
            _ = try await supervisor.startMachine(named: "dev")
            _ = try await supervisor.checkIn(dev.id, worker: 7, control: control)
            try await supervisor.report(.running, detail: nil, for: dev.id)
        }
        return dev
    }

    @Test func startsWithTheStandardChoices() async throws {
        let dev = try await machines(running: true)
        let model = model()
        await model.load()
        #expect(model.window == .seconds(24 * 3600) && model.hidesPersonalDetails)
        #expect(model.parts == Set(DiagnosticsPart.allCases).subtracting([.audit]))
        #expect(model.machine == dev.id && model.machineName == "dev")
        #expect(model.isOn(.guest) && !model.isOn(.audit))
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
        guard case .saved(let saved, let bytes, _) = model.phase else {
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

    // A machine deleted and made again under its name while the sheet is open is another machine (design 4.17).
    @Test func keepsTheMachineByItsIdentifier() async throws {
        let dev = try await machines(running: false)
        let model = model()
        await model.load()
        #expect(model.machine == dev.id)

        try await supervisor.deleteMachine(named: "dev")
        let again = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        await model.choose(window: .seconds(3600))

        #expect(again.id != dev.id && model.machine == nil && model.machineName == nil)
        #expect(model.plan?.row(.guest)?.reason == "choose a machine that runs")
    }

    // The plan is asked again, and the saved archive's request and log reads are of the chosen window.
    @Test func aChosenWindowAsksForItsPlan() async throws {
        try await machines(running: true)
        let model = model()
        await model.load()
        _ = try await supervisor.createMachine(
            MachineRequest(name: "web", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))

        await model.choose(window: .seconds(7 * 24 * 3600))

        #expect(model.window == .seconds(7 * 24 * 3600))
        #expect(model.plan?.machines.map(\.name).sorted() == ["dev", "web"])
        await model.save(to: URL(filePath: "/tmp/OSMates-Diagnostics.zip"))
        let zip = try ZipReader(try #require(written.withLock { $0.first?.data }))
        let manifest = try JSONDecoder().decode(
            SavedManifest.self, from: Data(try #require(zip.text("manifest.json")).utf8))
        #expect(manifest.request.windowSeconds == 7 * 24 * 3600)
        #expect(logs.asked.map(\.start).min() == Self.date - 7 * 24 * 3600, "\(logs.asked)")
        #expect(logs.asked.map(\.end).max() == Self.date, "\(logs.asked)")
    }

    struct SavedManifest: Decodable {
        struct Request: Decodable {
            var windowSeconds: Int64
        }

        var request: Request
    }

    // The plan of the person's last choice stays, whichever answer comes last.
    @Test func dropsAPlanAnotherChoiceReplaced() async throws {
        try await machines(running: true)
        let model = model()
        service.delay("library", by: .milliseconds(400))
        let first = Task { await model.load() }
        while !service.calls.contains("library") {
            try await Task.sleep(for: .milliseconds(10))
        }
        service.delay("library", by: .zero)
        await model.choose(machine: nil)
        await first.value

        #expect(model.machine == nil)
        #expect(model.plan?.row(.guest)?.reason == "choose a machine that runs")
    }

    @Test func aFileThatCannotBeWrittenSaysWhichAndWhy() async throws {
        try await machines(running: true)
        let model = model(write: { _, _ in throw CocoaError(.fileWriteVolumeReadOnly) })
        await model.load()

        await model.save(to: URL(filePath: "/Volumes/Backup/OSMates-Diagnostics.zip"))

        guard case .failed(.saving(let file, let reason)) = model.phase else {
            Issue.record("\(model.phase)")
            return
        }
        #expect(file == "OSMates-Diagnostics.zip" && !reason.isEmpty)
    }

    @Test func savedSaysWhatWasLeftOut() async throws {
        try await machines(running: false)
        let model = model()
        await model.load()

        await model.save(to: URL(filePath: "/tmp/OSMates-Diagnostics.zip"))

        guard case .saved(_, _, let leftOut) = model.phase else {
            Issue.record("\(model.phase)")
            return
        }
        #expect(leftOut.contains { $0.why == "dev is not running" }, "\(leftOut)")
    }
}
