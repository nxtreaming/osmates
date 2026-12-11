import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Observation
import Synchronization
import Testing

@testable import OSMatesPresentation

// Activity over the trail's reader and a trail in memory: rows joined, filtered and paged in the app, the tail after the
// trail's end, the Machine picker from every machine the trail knows (ADR-0107 point 7).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ActivityModelTests {
    final class Clock: Sendable {
        private let current = Mutex(Date(timeIntervalSince1970: 2_000_000_000))

        var now: Date { current.withLock { $0 } }

        func advance(minutes: Double) {
            current.withLock { $0 = $0.addingTimeInterval(minutes * 60) }
        }
    }

    // The reader, with the queries Activity sent; the next `failures` pages and `machineFailures` machine lists fail,
    // as while osmatesd restarts.
    final class Spy: AuditService, Sendable {
        let reader: AuditReader
        let queries = Mutex<[AuditQuery]>([])
        let machinesAsked = Mutex(0)
        let failures = Mutex(0)
        let machineFailures = Mutex(0)

        init(_ reader: AuditReader) {
            self.reader = reader
        }

        func auditRecords(_ query: AuditQuery) async throws -> AuditPage {
            queries.withLock { $0.append(query) }
            let fails = failures.withLock { failures in
                defer { failures = max(failures - 1, 0) }
                return failures > 0
            }
            if fails {
                throw ServiceError.storageFailed("osmatesd is restarting.")
            }
            return try await reader.auditRecords(query)
        }

        // While true, a list of the machines waits until `releaseMachines()`.
        let holdsMachines = Mutex(false)
        let heldMachines = Mutex<CheckedContinuation<Void, Never>?>(nil)

        func auditMachines() async throws -> [AuditedMachine] {
            if holdsMachines.withLock({ $0 }) {
                await withCheckedContinuation { continuation in heldMachines.withLock { $0 = continuation } }
            }
            machinesAsked.withLock { $0 += 1 }
            let fails = machineFailures.withLock { failures in
                defer { failures = max(failures - 1, 0) }
                return failures > 0
            }
            if fails {
                throw ServiceError.storageFailed("osmatesd is restarting.")
            }
            return try await reader.auditMachines()
        }

        var isMachinesHeld: Bool {
            heldMachines.withLock { $0 != nil }
        }

        func releaseMachines() {
            holdsMachines.withLock { $0 = false }
            let held = heldMachines.withLock { held in
                defer { held = nil }
                return held
            }
            held?.resume()
        }

        // While true, a check waits until `releaseVerify()`; one that fails throws this.
        let holdsVerify = Mutex(false)
        let heldVerify = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let verifyFailure = Mutex<ServiceError?>(nil)

        func verifyAudit() async throws -> AuditVerification {
            if holdsVerify.withLock({ $0 }) {
                await withCheckedContinuation { continuation in heldVerify.withLock { $0 = continuation } }
            }
            if let failure = verifyFailure.withLock({ $0 }) { throw failure }
            return try await reader.verifyAudit()
        }

        var isVerifyHeld: Bool {
            heldVerify.withLock { $0 != nil }
        }

        func releaseVerify() {
            let held = heldVerify.withLock { held in
                defer { held = nil }
                return held
            }
            held?.resume()
        }
    }

    static let agent = AuditActor(
        kind: .agent, session: "500@1999999990", client: "claude-code", clientKind: "team",
        organization: "Anthropic PBC")
    static let person = AuditActor(kind: .app)

    let store = FakeAuditStore()
    let heads = FakeAuditHeads()
    let clock = Clock()
    let trail: AuditTrail
    let spy: Spy
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    let recordingStore = FakeRecordingStore()

    init() {
        let clock = clock
        trail = AuditTrail(
            store: store, heads: heads,
            identity: AuditTrail.Identity(build: "b", version: "1", processIdentifier: 1, account: "me"),
            now: { clock.now })
        let trail = trail
        spy = Spy(
            AuditReader(
                store: store, heads: heads, snapshot: { await trail.snapshot() }, now: { clock.now },
                poll: .milliseconds(10)))
        library = .fake(store: FakeMachineStore())
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)))
    }

    func model(paging: ActivityModel.Paging = ActivityModel.Paging(), range: ActivityFilter.Range = .all) async
        -> ActivityModel
    {
        let clock = clock
        let model = ActivityModel(
            audit: spy, machines: supervisor, recordings: RecordingReader(store: recordingStore),
            timing: ActivityModel.Timing(tail: .milliseconds(200), retry: .milliseconds(20)), paging: paging,
            now: { clock.now })
        model.filter.range = range
        await model.load()
        return model
    }

    @discardableResult
    func call(
        _ tool: String, _ id: String, op: String, machine: AuditMachine? = AuditMachine(name: "dev"),
        by actor: AuditActor = agent, outcome: AuditOutcome = .ok
    ) async throws -> AuditTicket? {
        let ticket = try await trail.begin(
            AuditCall(op: op, machine: machine), by: actor, tool: AuditToolCall(name: tool, call: id))
        await trail.end(ticket, outcome, detail: [:])
        return ticket
    }

    func row(_ model: ActivityModel, tool: String) -> ActivityRow? {
        model.rows.first { $0.tool?.name == tool }
    }

    @Test func joinsACallWithItsResultAndJobEnd() async throws {
        await trail.open()
        let ticket = try await trail.begin(
            AuditCall(op: "exec", machine: AuditMachine(name: "dev"), startsJob: true), by: Self.agent,
            tool: AuditToolCall(name: "vm_exec", call: "7"))
        await trail.end(ticket, .ok, detail: [:])
        let status = JobStatus(
            id: JobID(), kind: .execute, summary: "", machine: "dev", state: .failed,
            result: .process(GuestProcessState(isRunning: false, exitCode: 2)))
        await trail.jobEnded(status, ticket: ticket)
        let model = await model()
        let exec = try #require(row(model, tool: "vm_exec"))
        #expect(exec.lines.count == 3 && exec.kind == .call)
        #expect(exec.records.map(\.record.type) == [.call, .result, .job])
        #expect(model.rows.filter { $0.kind == .result || $0.kind == .job }.isEmpty)
    }

    // Read back in time, a result's page comes before its call's.
    @Test func joinsAResultThatCameAPageBeforeItsCall() async throws {
        await trail.open()
        try await call("screen_capture", "1", op: "screenshot", outcome: AuditOutcome(.failed, error: "noDisplay"))
        let model = await model(paging: ActivityModel.Paging(pageSize: 1, wanted: 1000))
        let capture = try #require(row(model, tool: "screen_capture"))
        #expect(capture.outcome == .failed && capture.lines.count == 2)
    }

    // A call before the range whose result falls in it: the result is a row of its own once the range is read.
    @Test func aResultWithoutItsCallBecomesARowWhenLoadingEnds() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        await trail.close()
        clock.advance(minutes: 120)
        let file = try #require(store.names.first)
        var lines = AuditLine.lines(of: store.files[file]?.data ?? Data()).lines
        let last = try #require(lines.indices.last)
        var result = try AuditLine.parse(lines[last]).get().record
        try #require(result.type == .result)
        result.time = AuditRecord.time(clock.now.addingTimeInterval(-600))
        lines[last] = try AuditLine.encode(result).line.dropLast()
        store.setData(lines.reduce(Data()) { $0 + $1 + Data([0x0A]) }, of: file)
        let model = await model(range: .lastHour)
        #expect(model.rows.map(\.kind) == [.result])
        #expect(model.rows.first?.outcome == .ok)
    }

    @Test func showsEventsSessionsGapsAndPrunes() async throws {
        await trail.open()
        try await call("vm_info", "0", op: "info")
        clock.advance(minutes: 91 * 24 * 60)
        await trail.session(Self.agent, opened: true, detail: [:])
        await trail.recording(
            .opened(RecordingID(), machine: AuditMachine(name: "dev"), session: "500@1999999990", setting: .on))
        store.fail("The volume is full.")
        _ = try? await trail.begin(AuditCall(op: "deleteMachine"), by: Self.person, tool: nil)
        store.fail(nil)
        try await call("vm_info", "1", op: "info")
        let model = await model()
        let kinds = Set(model.rows.map(\.kind))
        #expect(kinds.isSuperset(of: [.session, .event, .gap, .prune, .file, .call]), "\(kinds)")
        #expect(model.rows.first { $0.kind == .gap }?.isProblem == true)
    }

    @Test func aLineThatIsNoRecordNamesItsFileAndLine() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        try await call("vm_info", "2", op: "info")
        await trail.close()
        let file = try #require(store.names.first)
        var lines = AuditLine.lines(of: store.files[file]?.data ?? Data()).lines
        lines.insert(Data("not a record".utf8), at: 2)
        store.setData(lines.reduce(Data()) { $0 + $1 + Data([0x0A]) }, of: file)
        let model = await model()
        let line = try #require(model.rows.first { $0.kind == .unreadable })
        #expect(line.file == file && line.line == 3)
        #expect(line.outcome == .unreadable && line.isProblem)
    }

    @Test func marksAChangedLine() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        await trail.close()
        let file = try #require(store.names.first)
        let text = String(decoding: store.files[file]?.data ?? Data(), as: UTF8.self)
        store.setData(Data(text.replacing("\"vm_info\"", with: "\"vm_list\"").utf8), of: file)
        let model = await model()
        let changed = try #require(row(model, tool: "vm_list"))
        #expect(changed.outcome == .changed && changed.isProblem)
        model.filter.problemsOnly = true
        await model.waitForRows()
        #expect(model.rows.contains { $0.id == changed.id })
    }

    @Test func filtersByMachineIdentifierOrAnyOfItsNames() async throws {
        await trail.open()
        let id = VirtualMachineID()
        try await call("vm_info", "1", op: "info", machine: AuditMachine(id: id, name: "dev"))
        try await call("vm_info", "2", op: "info", machine: AuditMachine(name: "renamed"))
        try await call("vm_info", "3", op: "info", machine: AuditMachine(id: id, name: "renamed"))
        try await call("vm_info", "4", op: "info", machine: AuditMachine(name: "other"))
        let model = await model()
        model.show(machine: id, names: ["dev", "renamed"])
        await model.waitForRows()
        #expect(Set(model.rows.compactMap(\.tool?.call)) == ["1", "2", "3"])
        model.filter.machine = nil
        await model.waitForRows()
        #expect(model.rows.compactMap(\.tool?.call).count == 4)
    }

    // A supervisor that records its machines' events in the test's trail.
    func recordedSupervisor() -> VirtualMachineSupervisor {
        VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(store: FakeMachineStore()),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            audit: trail)
    }

    // Until the trail holds `records`: a machine's event is written on a task of its own.
    func written(_ records: UInt64) async throws {
        try await eventually(timeout: .seconds(20)) { (await trail.snapshot().head?.seq ?? 0) >= records }
    }

    func request(_ name: String) -> MachineRequest {
        MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
    }

    // A throwaway clone made and deleted yesterday, between `kept`'s records.
    func deletedClone() async throws -> (kept: MachineConfiguration, clone: MachineConfiguration) {
        await trail.open()
        let recorded = recordedSupervisor()
        let kept = try await recorded.createMachine(request("kept"))
        let clone = MachineConfiguration(
            name: "kept-clone", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "alex"), isEphemeral: true)
        trail.note(
            .event(
                VirtualMachineEvent(sequence: 1, machine: clone.id, name: clone.name, date: clock.now, kind: .created),
                clone))
        try await written(3)
        try await call("vm_exec", "clone", op: "exec", machine: AuditMachine(id: clone.id, name: "kept-clone"))
        trail.note(
            .event(
                VirtualMachineEvent(sequence: 2, machine: clone.id, name: clone.name, date: clock.now, kind: .deleted),
                nil))
        try await written(6)
        clock.advance(minutes: 24 * 60)
        for index in 0..<30 {
            try await call("vm_info", "\(index)", op: "info", machine: AuditMachine(id: kept.id, name: "kept"))
        }
        return (kept, clone)
    }

    // The picker lists the library's machines whatever rows load; Other Machine… reads the trail's only once asked, and
    // its choice stays chosen until the person changes it.
    @Test func otherMachineListsADeletedCloneWhateverTheRangeAndPages() async throws {
        let (_, clone) = try await deletedClone()
        let model = await model(paging: ActivityModel.Paging(pageSize: 10, wanted: 5), range: .today)
        #expect(!model.rows.contains { $0.machine?.id == clone.id })
        #expect(!model.machines.lists(clone.id), "\(model.machines.choices)")
        #expect(spy.machinesAsked.withLock { $0 } == 0)
        await model.readOtherMachines()
        guard case .read(let machines)? = model.otherMachines else {
            Issue.record("not read: \(String(describing: model.otherMachines))")
            return
        }
        let other = try #require(machines.first { $0.id == clone.id })
        #expect(other.deleted != nil && other.isEphemeral && other.names == ["kept-clone"])
        model.show(machine: other.id, names: Set(other.names))
        model.endOtherMachines()
        await model.waitForRows()
        #expect(model.rows.isEmpty && model.filter.machine?.id == clone.id)
        guard case .machine(let chosen) = model.machineChoice else {
            Issue.record("\(model.machineChoice)")
            return
        }
        #expect(chosen.id == clone.id && chosen.names == ["kept-clone"])
        model.filter.range = .all
        await model.load()
        await model.waitForRows()
        #expect(model.rows.contains { $0.tool?.call == "clone" })
        // Its rows are loaded now and say it was deleted; the picker still lists the library alone.
        #expect(!model.machines.lists(clone.id))
        #expect(
            model.machineChoice == .machine(MachineFilter.Machine(id: clone.id, names: ["kept-clone"], kind: .deleted)))
    }

    // What the Machine picker reads changes with the filter's machine and the library, never with a search key,
    // another filter, a sort or the rows loaded.
    @Test func aSearchKeyLeavesTheMachinePickerAsItIs() async throws {
        let (kept, clone) = try await deletedClone()
        let model = await model(range: .today)
        let changes = Counter()
        func follow() {
            withObservationTracking {
                _ = model.machines
                _ = model.machineChoice
            } onChange: {
                changes.add()
            }
        }
        follow()
        for text in ["i", "in", "inf", "info"] {
            model.filter.search = text
            await model.waitForRows()
        }
        model.filter.problemsOnly = true
        model.filter.from = .agents
        model.sort = ActivitySort(.machine, ascending: true)
        await model.waitForRows()
        #expect(changes.value == 0)
        model.show(machine: kept.id, names: ["kept"])
        #expect(changes.value == 1)
        #expect(model.machineChoice.id == kept.id)
        follow()
        model.filter.search = ""
        model.filter.problemsOnly = false
        model.filter.machine = nil
        model.filter.range = .all
        await model.load()
        #expect(changes.value == 2)
        #expect(model.machineChoice == .all && !model.machines.lists(clone.id))
    }

    // Newest made first, as the person last saw them.
    @Test func otherMachinesComeNewestFirst() async throws {
        await trail.open()
        let recorded = recordedSupervisor()
        let older = try await recorded.createMachine(request("older"))
        clock.advance(minutes: 1)
        let newer = try await recorded.createMachine(request("newer"))
        try await written(3)
        let model = await model()
        await model.readOtherMachines()
        guard case .read(let machines)? = model.otherMachines else {
            Issue.record("not read: \(String(describing: model.otherMachines))")
            return
        }
        #expect(machines.map(\.id) == [newer.id, older.id])
    }

    // Opening, reloading and the tail never read the trail's machines; Other Machine… reads them, and again while it
    // shows when the tail reads a machine made, never for a file's start. The library is read again then too.
    @Test func readsTheTrailsMachinesOnlyWhenAsked() async throws {
        await trail.open()
        let recorded = recordedSupervisor()
        _ = try await recorded.createMachine(request("first"))
        try await written(2)
        let clock = clock
        let model = ActivityModel(
            audit: spy, machines: recorded, recordings: RecordingReader(store: recordingStore),
            timing: ActivityModel.Timing(tail: .milliseconds(200), retry: .milliseconds(20)), now: { clock.now })
        model.filter.range = .all
        await model.load()
        model.filter.range = .lastHour
        await model.load()
        model.filter.range = .all
        await model.load()
        #expect(spy.machinesAsked.withLock { $0 } == 0)
        #expect(model.machines.choices.count == 2)
        let tail = Task { await model.tail() }
        defer { tail.cancel() }
        try await eventually(timeout: .seconds(20)) { spy.queries.withLock { $0.contains { $0.wait > .zero } } }
        let second = try await recorded.createMachine(request("second"))
        // The picker can count the library's read before the tail took the record, which would read again below.
        try await eventually(timeout: .seconds(20)) {
            model.rows.contains { $0.op == "created" && $0.machine?.id == second.id }
        }
        try await eventually(timeout: .seconds(20)) { model.machines.choices.count == 3 }
        #expect(spy.machinesAsked.withLock { $0 } == 0)

        await model.readOtherMachines()
        #expect(spy.machinesAsked.withLock { $0 } == 1)
        // Bytes osmatesd did not write end the file; the next begins with a record the tail reads. The machines' events
        // carry the Mac's time, which retention would take for long past without a record of the test's time after them.
        try await call("vm_info", "last-in-file", op: "info")
        store.appendElsewhere(Data("not a record\n".utf8))
        try await call("vm_info", "next-file", op: "info")
        try await eventually(timeout: .seconds(20)) { model.rows.contains { $0.tool?.call == "next-file" } }
        #expect(model.rows.filter { $0.kind == .file }.count == 2)
        #expect(spy.machinesAsked.withLock { $0 } == 1, "a file's start is no machine change")
        _ = try await recorded.createMachine(request("third"))
        try await eventually(timeout: .seconds(20)) {
            if case .read(let machines)? = model.otherMachines { machines.count == 3 } else { false }
        }
        try await eventually(timeout: .seconds(20)) { model.machines.choices.count == 4 }
        #expect(spy.machinesAsked.withLock { $0 } == 2)

        model.endOtherMachines()
        _ = try await recorded.createMachine(request("fourth"))
        try await eventually(timeout: .seconds(20)) { model.machines.choices.count == 5 }
        #expect(spy.machinesAsked.withLock { $0 } == 2)
    }

    // A failed read says why, Try Again reads again, and a later failed read keeps the machines read before.
    @Test func aFailedReadOfOtherMachinesSaysWhyAndIsTriedAgain() async throws {
        await trail.open()
        let recorded = recordedSupervisor()
        _ = try await recorded.createMachine(request("first"))
        try await written(2)
        let model = await model()
        spy.machineFailures.withLock { $0 = 1 }
        await model.readOtherMachines()
        guard case .failed? = model.otherMachines else {
            Issue.record("no failure: \(String(describing: model.otherMachines))")
            return
        }
        await model.readOtherMachines()
        guard case .read(let machines)? = model.otherMachines, machines.count == 1 else {
            Issue.record("not read: \(String(describing: model.otherMachines))")
            return
        }
        spy.machineFailures.withLock { $0 = 1 }
        await model.readOtherMachines()
        guard case .read(let kept)? = model.otherMachines else {
            Issue.record("the machines read before went: \(String(describing: model.otherMachines))")
            return
        }
        #expect(kept.count == 1)
    }

    // A read that ends after its sheet closed changes nothing.
    @Test func aReadWhoseSheetClosedIsForgotten() async throws {
        let model = await model()
        spy.holdsMachines.withLock { $0 = true }
        let reading = Task { await model.readOtherMachines() }
        try await eventually(timeout: .seconds(20)) { spy.isMachinesHeld }
        model.endOtherMachines()
        spy.releaseMachines()
        await reading.value
        #expect(model.otherMachines == nil)
    }

    // A request for a machine osmatesd never knew names it alone: the picker shows that name, and All Machines clears it.
    @Test func aMachineKnownOnlyByItsNameShowsAsThatName() async throws {
        await trail.open()
        try await call("vm_start", "1", op: "start", machine: AuditMachine(name: "no-such-machine"))
        try await call("vm_info", "2", op: "info")
        let model = await model()
        let row = try #require(model.rows.first { $0.tool?.call == "1" })
        model.show(try #require(row.machine))
        #expect(model.machineChoice == .named("no-such-machine"))
        await model.waitForRows()
        #expect(model.rows.compactMap(\.tool?.call) == ["1"])
        model.machineChoice = .all
        await model.waitForRows()
        #expect(model.filter.machine == nil && model.rows.compactMap(\.tool?.call).count == 2)
    }

    // A new day changes no row, and marks every one changed so the table reads its time against the day.
    @Test func aNewDayChangesEveryRowsContents() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        try await call("vm_info", "2", op: "info")
        let model = await model()
        let shown = model.listing
        model.dayChanged()
        await model.waitForRows()
        #expect(model.listing.generation == shown.generation, "the same day")
        clock.advance(minutes: 24 * 60)
        model.dayChanged()
        await model.waitForRows()
        #expect(model.listing.rows.map(\.id) == shown.rows.map(\.id))
        #expect(model.listing.change == .contents(IndexSet(shown.rows.indices)))
        #expect(!Calendar.current.isDate(model.listing.today, inSameDayAs: shown.today))
    }

    // Navigating here for a machine keeps the range and starts the rest afresh.
    @Test func navigationKeepsTheRangeAndClearsTheRest() async throws {
        await trail.open()
        let made = try await supervisor.createMachine(request("kept"))
        let model = await model(range: .last7Days)
        model.filter.from = .agents
        model.filter.problemsOnly = true
        model.filter.search = "info"
        model.filter.session = "500@1999999990"
        model.sort = ActivitySort(.machine, ascending: true)
        model.navigate(to: made.id)
        #expect(model.filter.range == .last7Days)
        #expect(model.filter.machine == ActivityFilter.Machine(id: made.id, names: ["kept"]))
        #expect(model.filter.from == .everyone && !model.filter.problemsOnly)
        #expect(model.filter.search.isEmpty && model.filter.session == nil)
        #expect(model.sort == ActivitySort(.machine, ascending: true), "the sort is no filter")
        model.navigate(to: nil)
        #expect(model.filter.machine == nil && model.filter.range == .last7Days)
    }

    // All Sessions clears the session alone.
    @Test func allSessionsKeepsTheOtherFilters() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        try await call("vm_info", "2", op: "info", by: AuditActor(kind: .cli, session: "600@1", client: "codex"))
        let model = await model()
        model.filter.problemsOnly = false
        model.filter.from = .agents
        model.filter.search = "vm_info"
        model.show(machine: nil, names: ["dev"])
        model.filter.session = Self.agent.session
        await model.waitForRows()
        #expect(model.rows.compactMap(\.tool?.call) == ["1"])
        model.filter.session = nil
        await model.waitForRows()
        #expect(Set(model.rows.compactMap(\.tool?.call)) == ["1", "2"])
        #expect(model.filter.from == .agents && model.filter.search == "vm_info")
        #expect(model.filter.machine == ActivityFilter.Machine(id: nil, names: ["dev"]))
    }

    // A row's machine, by its identifier or, without one, by a name a loaded row gave it.
    @Test func showsARowsMachineWithEveryNameItHad() async throws {
        await trail.open()
        let recorded = recordedSupervisor()
        let made = try await recorded.createMachine(request("dev"))
        try await written(2)
        try await call("vm_info", "1", op: "info", machine: AuditMachine(name: "dev"))
        let model = await model()
        let row = try #require(model.rows.first { $0.tool?.call == "1" })
        model.show(try #require(row.machine))
        #expect(model.filter.machine == ActivityFilter.Machine(id: made.id, names: ["dev"]))
    }

    @Test func filtersByFrom() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        try await call("vm_info", "2", op: "info", by: Self.person)
        try await call("vm_info", "3", op: "info", by: AuditActor(kind: .cli, session: "600@1", client: "codex"))
        let model = await model()
        model.filter.from = .agents
        await model.waitForRows()
        #expect(Set(model.rows.compactMap(\.tool?.call)) == ["1", "3"])
        model.filter.from = .you
        await model.waitForRows()
        #expect(model.rows.compactMap(\.tool?.call) == ["2"])
        model.filter.from = .client("codex")
        await model.waitForRows()
        #expect(model.rows.compactMap(\.tool?.call) == ["3"])
        model.filter.from = .osmates
        await model.waitForRows()
        #expect(model.rows.allSatisfy { $0.actor?.kind == .osmatesd })
        #expect(model.clients.compactMap(\.client) == ["codex", "claude-code"])
    }

    @Test func problemsOnly() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        try await call(
            "input_actions", "2", op: "perform", outcome: AuditOutcome(.asked, operation: "typing into dev"))
        try await call("vm_exec", "3", op: "exec", outcome: AuditOutcome(.refused, reason: "profile"))
        let model = await model()
        model.filter.problemsOnly = true
        await model.waitForRows()
        #expect(Set(model.rows.compactMap(\.tool?.call)) == ["2", "3"])
        #expect(model.rows.compactMap(\.outcome).contains(.asked))
    }

    @Test func searchesTheRowsWords() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        try await call("screen_capture", "2", op: "screenshot", machine: AuditMachine(name: "build-server"))
        let model = await model()
        model.filter.search = "BUILD screen"
        await model.waitForRows()
        #expect(model.rows.compactMap(\.tool?.call) == ["2"])
        model.filter.search = "nothing-like-this"
        await model.waitForRows()
        #expect(model.rows.isEmpty)
    }

    // The views' words: search finds them and the Action and From columns sort by them.
    @Test func rowsCarryTheViewsWords() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        try await call("vm_exec", "2", op: "exec", by: Self.person)
        let clock = clock
        let words = ActivityRow.Words(
            action: { $0.tool?.name == "vm_exec" ? "Run a program" : "Read its details" },
            from: { $0?.kind == .app ? "You" : "An agent" })
        let model = ActivityModel(
            audit: spy, machines: supervisor, recordings: RecordingReader(store: recordingStore), words: words,
            now: { clock.now })
        model.filter.range = .all
        await model.load()
        let exec = try #require(model.rows.first { $0.tool?.call == "2" })
        #expect(exec.action == "Run a program" && exec.from == "You")
        model.filter.search = "program"
        await model.waitForRows()
        #expect(model.rows.compactMap(\.tool?.call) == ["2"])
        model.filter.search = "VM_INFO"
        await model.waitForRows()
        #expect(model.rows.compactMap(\.tool?.call) == ["1"], "the trail's own names too, whatever their case")
        model.filter.search = ""
        model.sort = ActivitySort(.action, ascending: true)
        await model.waitForRows()
        #expect(model.rows.compactMap(\.tool?.call) == ["1", "2"])
        model.sort = ActivitySort(.from, ascending: true)
        await model.waitForRows()
        #expect(model.rows.compactMap(\.tool?.call) == ["1", "2"])
    }

    func calls(_ count: Int) async throws {
        await trail.open()
        for index in 0..<count {
            try await call("vm_info", "\(index)", op: "info")
        }
    }

    @Test func loadsTheFirstPageOnly() async throws {
        try await calls(30)
        let model = await model(paging: ActivityModel.Paging(pageSize: 10, nearEnd: 2, wanted: 4))
        #expect(spy.queries.withLock { $0.count } == 1 && model.hasMore)
        #expect(model.records == 10)
    }

    @Test func loadsMoreNearTheEnd() async throws {
        try await calls(30)
        let model = await model(paging: ActivityModel.Paging(pageSize: 10, nearEnd: 2, wanted: 4))
        try #require(!model.rows.isEmpty)
        await model.rowShown(at: 0)
        #expect(spy.queries.withLock { $0.count } == 1)
        await model.rowShown(at: model.rows.count - 1)
        #expect(spy.queries.withLock { $0.count } == 2)
        #expect(spy.queries.withLock { $0.last?.before } != nil)
    }

    @Test func loadsMoreWhileFewerThan200RowsMatch() async throws {
        try await calls(30)
        let model = await model(paging: ActivityModel.Paging(pageSize: 10))
        #expect(!model.hasMore && model.records == store.records.count)
        #expect(spy.queries.withLock { $0.count } > 1)
    }

    @Test func stopsAtTheRangeStart() async throws {
        try await calls(3)
        clock.advance(minutes: 120)
        try await call("vm_info", "late", op: "info")
        let model = await model(range: .lastHour)
        #expect(model.rows.compactMap(\.tool?.call) == ["late"])
        #expect(!model.hasMore && !model.isCapped)
        #expect(spy.queries.withLock { $0.first?.since } == clock.now.addingTimeInterval(-3600))
    }

    // A filter that keeps nothing pages to the range's start, and each page's rows are filtered once, alone.
    @Test func eachPageIsFilteredAlone() async throws {
        try await calls(30)
        let clock = clock
        let model = ActivityModel(
            audit: spy, machines: supervisor, recordings: RecordingReader(store: recordingStore),
            paging: ActivityModel.Paging(pageSize: 10), now: { clock.now })
        model.filter.range = .all
        model.filter.search = "nothing-like-this"
        await model.load()
        #expect(!model.hasMore && model.records == store.records.count && model.rows.isEmpty)
        #expect(spy.queries.withLock { $0.count } > 5)
        #expect(model.listingRowsRead == model.loadedRows, "\(model.listingRowsRead) of \(model.loadedRows)")
        model.filter.search = "vm_info"
        await model.waitForRows()
        #expect(model.rows.count == 30)
    }

    // A page further back while a column sorts joins the rows in their order, ties after those shown.
    @Test func aPageJoinsTheSortedRowsInTheirOrder() async throws {
        try await calls(30)
        let model = await model(paging: ActivityModel.Paging(pageSize: 10, nearEnd: 2, wanted: 4))
        model.sort = ActivitySort(.action, ascending: true)
        await model.waitForRows()
        let read = model.listingRowsRead
        await model.loadMore()
        #expect(model.listingRowsRead - read < model.loadedRows, "the page alone")
        let shown = model.rows.map(\.id)
        model.sort = .newestFirst
        model.sort = ActivitySort(.action, ascending: true)
        await model.waitForRows()
        #expect(model.rows.map(\.id) == shown, "as a listing of every row sorts them")
    }

    @Test func stopsAt100000RecordsWithItsNote() async throws {
        try await calls(30)
        let model = await model(paging: ActivityModel.Paging(pageSize: 10, maximumRecords: 20))
        #expect(model.isCapped && !model.hasMore && model.records == 20)
    }

    @Test func tailWaitsAfterTheEnd() async throws {
        try await calls(2)
        let model = await model()
        let tail = Task { await model.tail() }
        try await eventually(timeout: .seconds(20)) { spy.queries.withLock { $0.contains { $0.wait > .zero } } }
        try await call("input_actions", "live", op: "perform")
        try await eventually(timeout: .seconds(20)) {
            model.rows.first?.tool?.call == "live" && model.rows.first?.outcome == .ok
        }
        tail.cancel()
        let waiting = try #require(spy.queries.withLock { $0.first { $0.wait > .zero } })
        #expect(waiting.after != nil && waiting.newestFirst == false && waiting.wait == .milliseconds(200))
    }

    // The tail's page fails, and so does the first reload; the next reload brings the tail back.
    @Test func aFailedReloadIsTriedAgain() async throws {
        try await calls(2)
        let model = await model()
        spy.failures.withLock { $0 = 2 }
        let tail = Task { await model.tail() }
        try await eventually(timeout: .seconds(20)) { model.problem == nil && spy.failures.withLock { $0 } == 0 }
        try await call("input_actions", "after", op: "perform")
        try await eventually(timeout: .seconds(20)) { model.rows.first?.tool?.call == "after" }
        tail.cancel()
        #expect(model.isLoaded)
    }

    // The tail's rows count apart from the range's, and as many as a range may load bring a reload.
    @Test func aLongTailLoadsTheRangeAgain() async throws {
        try await calls(2)
        let model = await model(paging: ActivityModel.Paging(pageSize: 10, maximumRecords: 8))
        let read = model.records
        let tail = Task { await model.tail() }
        try await eventually(timeout: .seconds(20)) { spy.queries.withLock { $0.contains { $0.wait > .zero } } }
        try await call("vm_info", "tail-1", op: "info")
        try await eventually(timeout: .seconds(20)) { model.rows.first?.tool?.call == "tail-1" }
        #expect(model.records == read && !model.isCapped)
        for index in 2...8 {
            try await call("vm_info", "tail-\(index)", op: "info")
        }
        try await eventually(timeout: .seconds(20)) { spy.queries.withLock { $0.filter(\.newestFirst).count } >= 2 }
        try await eventually(timeout: .seconds(20)) { model.rows.first?.tool?.call == "tail-8" && !model.isLoading }
        tail.cancel()
        #expect(model.isCapped && model.rows.filter { $0.tool?.call == "tail-8" }.count == 1)
    }

    // A link may ask for a machine before the library is read: its name joins once it is.
    @Test func aMachineAskedForBeforeTheLibraryTakesItsName() async throws {
        await trail.open()
        let made = try await supervisor.createMachine(
            MachineRequest(name: "kept", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        try await call("vm_info", "1", op: "info", machine: AuditMachine(name: "kept"))
        try await call("vm_info", "2", op: "info", machine: AuditMachine(name: "other"))
        let clock = clock
        let model = ActivityModel(
            audit: spy, machines: supervisor, recordings: RecordingReader(store: recordingStore),
            timing: ActivityModel.Timing(tail: .milliseconds(200), retry: .milliseconds(20)), now: { clock.now })
        model.filter.range = .all
        model.navigate(to: made.id)
        #expect(model.filter.machine == ActivityFilter.Machine(id: made.id, names: []))
        await model.load()
        #expect(model.filter.machine?.names == ["kept"])
        #expect(model.rows.compactMap(\.tool?.call) == ["1"])
        model.navigate(to: nil)
        #expect(model.filter.machine == nil)
    }

    @Test func anEmptyRangeStillTails() async throws {
        try await calls(1)
        clock.advance(minutes: 120)
        let model = await model(range: .lastHour)
        #expect(model.rows.isEmpty)
        let tail = Task { await model.tail() }
        try await eventually(timeout: .seconds(20)) { spy.queries.withLock { $0.contains { $0.wait > .zero } } }
        try await call("vm_info", "new", op: "info")
        try await eventually(timeout: .seconds(20)) { model.rows.contains { $0.tool?.call == "new" } }
        tail.cancel()
    }

    final class Counter: Sendable {
        private let count = Mutex(0)

        var value: Int { count.withLock { $0 } }

        func add() {
            count.withLock { $0 += 1 }
        }
    }

    // Each listing the model shows, as the table sees them; counted as it changes, read once it did.
    final class Changes: Sendable {
        private let changes = Mutex(0)
        private let listings = Mutex<[ActivityListing]>([])

        var count: Int { changes.withLock { $0 } }
        var shown: [ActivityListing] { listings.withLock { $0 } }

        @MainActor
        func follow(_ model: ActivityModel) {
            withObservationTracking {
                _ = model.listing
            } onChange: {
                self.changes.withLock { $0 += 1 }
                Task { @MainActor in
                    self.listings.withLock { $0.append(model.listing) }
                    self.follow(model)
                }
            }
        }
    }

    // Each change shows a new listing that says whether the table reloads all rows or some.
    @Test func eachChangeShowsAListingThatSaysHowItDiffers() async throws {
        try await calls(30)
        let model = await model(paging: ActivityModel.Paging(pageSize: 10, nearEnd: 2, wanted: 4))
        let first = model.listing.generation
        let before = model.rows.count
        await model.loadMore()
        #expect(model.listing.generation > first && model.rows.count > 5)
        #expect(model.listing.change == .added(above: 0, below: model.rows.count - before, changed: []))
        let paged = model.listing.generation
        model.filter.problemsOnly = true
        model.filter.problemsOnly = true
        await model.waitForRows()
        #expect(model.listing.generation == paged + 1 && model.rows.isEmpty)
        model.filter.problemsOnly = false
        model.sort = ActivitySort(.machine, ascending: true)
        await model.waitForRows()
        #expect(model.listing.generation == model.newestListing && model.listing.change == .rows)
        model.sort = .newestFirst
        await model.waitForRows()
        let index = try #require(model.listing.index(of: model.rows[3].id))
        #expect(index == 3 && model.listing[model.rows[3].id] == model.rows[3])
    }

    // The rows shown, all still there in a run of their own, keep their places: a cleared search adds the others above
    // and below them. Rows that come between them replace them.
    @Test func rowsAroundTheShownOnesAreAddedAndOthersReplaceThem() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        try await call("vm_exec", "2", op: "exec", outcome: AuditOutcome(.refused, reason: "profile"))
        try await call("vm_info", "3", op: "info")
        try await call("vm_exec", "4", op: "exec", outcome: AuditOutcome(.refused, reason: "profile"))
        try await call("vm_info", "5", op: "info")
        let model = await model()
        let all = model.rows.map(\.id)
        let index = try #require(model.rows.firstIndex { $0.tool?.call == "3" })
        model.filter.search = "3"
        await model.waitForRows()
        #expect(model.rows.compactMap(\.tool?.call) == ["3"])

        model.filter.search = ""
        await model.waitForRows()
        #expect(model.rows.map(\.id) == all)
        #expect(model.listing.change == .added(above: index, below: all.count - index - 1, changed: []))

        model.filter.problemsOnly = true
        await model.waitForRows()
        #expect(model.rows.compactMap(\.tool?.call) == ["4", "2"])
        model.filter.problemsOnly = false
        await model.waitForRows()
        #expect(model.listing.change == .rows)
    }

    // A call's result that joins it changes its row and no other: the table reloads only that row.
    @Test func aJoinedResultReloadsOnlyItsRow() async throws {
        try await calls(3)
        let model = await model()
        let tail = Task { await model.tail() }
        try await eventually(timeout: .seconds(20)) { spy.queries.withLock { $0.contains { $0.wait > .zero } } }
        let ticket = try await trail.begin(
            AuditCall(op: "perform", machine: AuditMachine(name: "dev")), by: Self.agent,
            tool: AuditToolCall(name: "input_actions", call: "live"))
        try await eventually(timeout: .seconds(20)) { model.rows.first?.tool?.call == "live" }
        #expect(model.rows.first?.outcome == .pending)
        #expect(model.listing.change == .added(above: 1, below: 0, changed: []), "the tail's row comes above")
        let before = model.listing
        await trail.end(ticket, AuditOutcome(.refused, reason: "profile"), detail: [:])
        try await eventually(timeout: .seconds(20)) { model.rows.first?.outcome == .refused }
        tail.cancel()
        #expect(model.listing.change == .contents(IndexSet(integer: 0)))
        #expect(model.listing.after == before.generation && model.rows.count == before.rows.count)
    }

    // A burst of calls changes the table once, `coalesce` after the change before it, on a clock only the test moves.
    @Test func theTailChangesTheTableOncePerInterval() async throws {
        try await calls(2)
        let (clock, interval) = (clock, ManualClock())
        let model = ActivityModel(
            audit: spy, machines: supervisor, recordings: RecordingReader(store: recordingStore),
            timing: ActivityModel.Timing(
                tail: .milliseconds(200), retry: .milliseconds(20), coalesce: .seconds(3), clock: interval),
            now: { clock.now })
        model.filter.range = .all
        await model.load()
        let changes = Changes()
        changes.follow(model)
        let tail = Task { await model.tail() }
        try await eventually(timeout: .seconds(20)) { spy.queries.withLock { $0.contains { $0.wait > .zero } } }
        try await call("input_actions", "first", op: "perform")
        try await eventually(timeout: .seconds(20)) { model.shows("first", passing: interval, every: .seconds(3)) }
        let before = changes.count
        for index in 1...5 {
            try await call("input_actions", "burst-\(index)", op: "perform")
        }
        try await eventually(timeout: .seconds(20)) { interval.sleepers == 1 }
        #expect(model.rows.first?.tool?.call == "first", "the burst waits for the interval")
        interval.advance(by: .seconds(3))
        try await eventually(timeout: .seconds(20)) { model.rows.first?.tool?.call == "burst-5" }
        tail.cancel()
        #expect(changes.count - before == 1, "\(changes.count - before) changes")
        #expect(model.rows.prefix(5).compactMap(\.tool?.call) == (1...5).reversed().map { "burst-\($0)" })
    }

    // A page that loads while the tail waits out the interval stays when the tail's rows show.
    @Test func aPageLoadedWhileTheTailWaitsStays() async throws {
        try await calls(30)
        let (clock, interval) = (clock, ManualClock())
        let model = ActivityModel(
            audit: spy, machines: supervisor, recordings: RecordingReader(store: recordingStore),
            timing: ActivityModel.Timing(
                tail: .milliseconds(200), retry: .milliseconds(20), coalesce: .seconds(2), clock: interval),
            paging: ActivityModel.Paging(pageSize: 10, nearEnd: 2, wanted: 4), now: { clock.now })
        model.filter.range = .all
        await model.load()
        #expect(model.records == 10 && model.hasMore)
        let tail = Task { await model.tail() }
        try await eventually(timeout: .seconds(20)) { spy.queries.withLock { $0.contains { $0.wait > .zero } } }
        try await call("input_actions", "first", op: "perform")
        try await eventually(timeout: .seconds(20)) { model.shows("first", passing: interval, every: .seconds(2)) }
        try await call("input_actions", "second", op: "perform")
        try await eventually(timeout: .seconds(20)) { interval.sleepers == 1 }
        await model.loadMore()
        #expect(model.records == 20 && model.rows.first?.tool?.call == "second")
        interval.advance(by: .seconds(2))
        // The tail asked for what came while it waited, showed its rows, and waits again.
        try await eventually(timeout: .seconds(20)) {
            spy.queries.withLock { queries in
                guard let drained = queries.lastIndex(where: { $0.after != nil && $0.wait == .zero }) else {
                    return false
                }
                return queries[(drained + 1)...].contains { $0.wait > .zero }
            }
        }
        tail.cancel()
        #expect(model.records == 20 && model.rows.first?.tool?.call == "second")
    }

    // Each keystroke of a search asks for a listing; only the newest shows, and never one asked for before it.
    @Test func onlyTheNewestListingShows() async throws {
        try await calls(2_000)
        let model = await model(paging: ActivityModel.Paging(wanted: 5_000))
        let changes = Changes()
        changes.follow(model)
        for text in ["1", "12", "123", "1234", "123"] {
            model.filter.search = text
        }
        await model.waitForRows()
        try await eventually(timeout: .seconds(20)) { changes.shown.last?.generation == model.newestListing }
        #expect(
            Set(model.rows.compactMap(\.tool?.call)) == Set((0..<2_000).map(String.init).filter { $0.contains("123") }))
        let generations = changes.shown.map(\.generation)
        #expect(generations == generations.sorted() && Set(generations).count == generations.count)
    }

    // A column sorts either way; rows that tie keep the trail's order, newest first.
    @Test func sortsByEachColumnAndKeepsTheTrailsOrderForTies() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info", machine: AuditMachine(name: "b"))
        clock.advance(minutes: 1)
        try await call("screen_capture", "2", op: "screenshot", machine: AuditMachine(name: "a"))
        clock.advance(minutes: 1)
        try await call("vm_info", "3", op: "info", machine: AuditMachine(name: "a"))
        clock.advance(minutes: 1)
        try await call("vm_exec", "4", op: "exec", machine: AuditMachine(name: "b"), outcome: AuditOutcome(.refused))
        let model = await model()
        let calls = { model.rows.compactMap(\.tool?.call) }
        model.sort = ActivitySort(.machine, ascending: true)
        await model.waitForRows()
        #expect(calls() == ["3", "2", "4", "1"])
        model.sort = ActivitySort(.machine, ascending: false)
        await model.waitForRows()
        #expect(calls() == ["4", "1", "3", "2"])
        model.sort = ActivitySort(.action, ascending: true)
        await model.waitForRows()
        #expect(calls() == ["2", "4", "3", "1"])
        model.sort = ActivitySort(.outcome, ascending: false)
        await model.waitForRows()
        #expect(calls().first == "4")
        model.sort = ActivitySort(.time, ascending: true)
        await model.waitForRows()
        #expect(calls() == ["1", "2", "3", "4"])
    }

    // 10,000 rows: each change returns at once and shows well within a second.
    @Test func filtersTenThousandRowsOffTheMainActor() async throws {
        await trail.open()
        let machines = [AuditMachine(name: "dev"), AuditMachine(name: "other")]
        for index in 0..<10_000 {
            try await call(
                "vm_info", "\(index)", op: "info", machine: machines[index % 2],
                outcome: index % 10 == 0 ? AuditOutcome(.refused) : .ok)
        }
        let model = await model(paging: ActivityModel.Paging(wanted: 20_000))
        #expect(model.rows.count > 10_000, "its calls and the file's first record")
        let changes: [(String, @MainActor () -> Void)] = [
            ("problems", { model.filter.problemsOnly = true }),
            ("all", { model.filter.problemsOnly = false }),
            ("machine", { model.show(machine: nil, names: ["other"]) }),
            ("search", { model.filter.search = "99" }),
            ("sort", { model.sort = ActivitySort(.action, ascending: true) }),
        ]
        for (name, change) in changes {
            let started = ContinuousClock.now
            change()
            let returned = ContinuousClock.now - started
            await model.waitForRows()
            let shown = ContinuousClock.now - started
            #expect(returned < .milliseconds(50), "\(name) held the main actor \(returned)")
            #expect(shown < .seconds(1), "\(name) showed after \(shown)")
        }
    }

    @Test func findsTheRecordingThatCoversARow() async throws {
        await trail.open()
        let machine = RecordedMachine(
            id: VirtualMachineID(), name: "dev", system: .linux, engine: .virtualization, setting: .on)
        let id = RecordingID()
        let opened = clock.now.addingTimeInterval(-60)
        let index =
            try RecordingIndexLine.open(at: opened, seq: 1, by: Self.agent, machine: machine).line
            + RecordingIndexLine.close(
                at: clock.now.addingTimeInterval(60), reason: .sessionEnded, calls: 1, files: 0, bytes: 0
            ).line
        recordingStore.seed(id, machine: machine.id, files: [RecordingFiles.index: index])
        try await call("vm_info", "1", op: "info", machine: AuditMachine(id: machine.id, name: "dev"))
        try await call("vm_info", "2", op: "info", machine: AuditMachine(id: VirtualMachineID(), name: "other"))
        let model = await model()
        let covered = try #require(model.rows.first { $0.tool?.call == "1" })
        #expect(await model.recording(for: covered)?.id == id)
        let other = try #require(model.rows.first { $0.tool?.call == "2" })
        #expect(await model.recording(for: other) == nil)
    }

    // Verify Trail… checks the whole trail, whatever the range and filters show.
    @Test func verifyingChecksTheWholeTrail() async throws {
        await trail.open()
        try await call("vm_info", "1", op: "info")
        let model = await model(range: .lastHour)

        await model.verify()

        guard case .done(let verification)? = model.verification else {
            Issue.record("no verification: \(String(describing: model.verification))")
            return
        }
        #expect(verification.problems.isEmpty && verification.files >= 1 && verification.last != nil)
    }

    @Test func aCheckOsmatesdCannotMakeSaysWhy() async throws {
        let model = await model()
        spy.verifyFailure.withLock { $0 = .auditUnavailable("The audit trail can't be read.") }

        await model.verify()

        guard case .failed(let error)? = model.verification else {
            Issue.record("no failure: \(String(describing: model.verification))")
            return
        }
        #expect(Explanation(error).description.contains("can't be read"))
    }

    // A check whose sheet closed, or that a later one replaced, changes nothing.
    @Test func aCheckWhoseSheetClosedIsForgotten() async throws {
        let model = await model()
        spy.holdsVerify.withLock { $0 = true }
        let checking = Task { await model.verify() }
        try await eventually(timeout: .seconds(20)) { spy.isVerifyHeld }
        guard case .checking? = model.verification else {
            Issue.record("not checking")
            return
        }

        model.endVerification()
        spy.holdsVerify.withLock { $0 = false }
        spy.releaseVerify()
        await checking.value

        #expect(model.verification == nil)
    }
}

extension ActivityModel {
    // The call answered at the table's top; a tail that waits out its interval meanwhile has the clock moved past it.
    func shows(_ call: String, passing interval: ManualClock, every coalesce: Duration) -> Bool {
        if interval.sleepers > 0 {
            interval.advance(by: coalesce)
        }
        return rows.first?.tool?.call == call && rows.first?.outcome == .ok
    }
}
