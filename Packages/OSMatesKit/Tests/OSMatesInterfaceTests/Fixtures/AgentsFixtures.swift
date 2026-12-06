import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

@testable import OSMatesInterface

@MainActor
final class AgentsFixtures {
    static let claude = AuditActor(
        kind: .agent, session: "41207@1793944800", client: "claude-code", clientKind: "team",
        organization: "Anthropic PBC")
    static let codex = AuditActor(
        kind: .agent, session: "41388@1793945100", client: "codex", clientKind: "team", organization: "OpenAI")
    static let codexCommand = AuditActor(
        kind: .cli, session: "42015@1793946300", client: "codex", clientKind: "team", organization: "OpenAI")
    static let person = AuditActor(kind: .app)

    // From noon of 6 November 2026 in UTC, the day's start in this Mac's time zone.
    nonisolated static func day(_ hour: Int, _ minute: Int, daysBefore: Int = 0) -> Date {
        let noon = Date(timeIntervalSince1970: 1_793_966_400 - TimeInterval(daysBefore * 24 * 3600))
        return Calendar.current.startOfDay(for: noon).addingTimeInterval(TimeInterval(hour * 3600 + minute * 60))
    }

    nonisolated static let now = day(14, 30)

    struct Entry {
        var at: Date
        var machine: String
        var by: AuditActor
        // A tool for an agent's call, an op for the person's.
        var action: String
        var outcome: AuditOutcome = .ok
    }

    static let refused = AuditOutcome(.refused, error: "notAllowed", text: "This client may not use this machine.")
    static let failed = AuditOutcome(.failed, error: "timedOut", text: "The guest did not answer in time.")

    // Oldest first, as the trail writes them.
    static let entries: [Entry] = [
        Entry(at: day(9, 12), machine: "fedora", by: person, action: "startMachine"),
        Entry(at: day(9, 13), machine: "ubuntu", by: claude, action: "vm_start"),
        Entry(at: day(9, 13), machine: "ubuntu", by: claude, action: "control_acquire"),
        Entry(at: day(9, 14), machine: "ubuntu", by: claude, action: "vm_exec"),
        Entry(at: day(9, 15), machine: "ubuntu", by: claude, action: "vm_exec", outcome: failed),
        Entry(at: day(9, 21), machine: "debian", by: codex, action: "vm_start"),
        Entry(at: day(9, 22), machine: "debian", by: codex, action: "screen_capture"),
        Entry(at: day(9, 22), machine: "debian", by: codex, action: "type_text"),
        Entry(at: day(9, 23), machine: "debian", by: codex, action: "vm_exec", outcome: refused),
        Entry(at: day(9, 40), machine: "debian", by: person, action: "createSnapshot"),
        Entry(at: day(10, 2), machine: "ubuntu", by: claude, action: "vm_write_file"),
        Entry(at: day(10, 3), machine: "ubuntu", by: claude, action: "vm_exec"),
        Entry(at: day(11, 18), machine: "fedora", by: codexCommand, action: "screen_capture"),
        Entry(at: day(11, 19), machine: "fedora", by: codexCommand, action: "input_actions"),
        Entry(at: day(12, 5), machine: "ubuntu", by: claude, action: "vm_snapshot"),
        Entry(at: day(12, 6), machine: "debian", by: codex, action: "type_text", outcome: failed),
        Entry(at: day(13, 1), machine: "ubuntu", by: person, action: "changeSetting"),
        Entry(at: day(13, 2), machine: "fedora", by: claude, action: "vm_start", outcome: refused),
        Entry(at: day(13, 30), machine: "debian", by: codex, action: "screen_text"),
        Entry(at: day(13, 44), machine: "ubuntu", by: claude, action: "vm_exec"),
        Entry(at: day(14, 2), machine: "debian", by: codex, action: "screen_capture"),
        Entry(at: day(14, 10), machine: "fedora", by: person, action: "stop"),
        Entry(at: day(14, 21), machine: "ubuntu", by: claude, action: "vm_read_file"),
        Entry(at: day(14, 28), machine: "debian", by: codex, action: "vm_snapshot"),
    ]

    let clock = Locked(AgentsFixtures.day(8, 0, daysBefore: 1))
    // What Activity reads as now.
    let today = Locked(AgentsFixtures.now)
    let store = FakeAuditStore()
    let heads = FakeAuditHeads()
    let trail: AuditTrail
    let supervisor: VirtualMachineSupervisor
    let recordingStore = FakeRecordingStore()
    var machines: [String: VirtualMachineID] = [:]
    let model: ActivityModel

    private init() {
        let (clock, today) = (clock, today)
        let trail = AuditTrail(
            store: store, heads: heads,
            identity: AuditTrail.Identity(build: "b", version: "1", processIdentifier: 1, account: "alex"),
            now: { clock.value })
        self.trail = trail
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(),
            library: .fake(store: FakeMachineStore()), hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        let reader = AuditReader(
            store: store, heads: heads, snapshot: { await trail.snapshot() }, poll: .milliseconds(20))
        model = ActivityModel(
            audit: reader, machines: supervisor,
            recordings: RecordingReader(store: recordingStore), words: ActivityWords.rowWords,
            now: { today.value })
    }

    static func activity() async throws -> AgentsFixtures {
        let fixtures = AgentsFixtures()
        try await fixtures.make()
        return fixtures
    }

    private func make() async throws {
        for name in ["ubuntu", "debian", "fedora"] {
            let made = try await supervisor.createMachine(
                MachineRequest(name: name, image: "debian-13", cpuCount: 2, memorySize: 4 << 30, diskSize: 32 << 30))
            machines[name] = made.id
        }
        await trail.open()
        try await writeClone()
        await trail.session(Self.claude, opened: true, detail: [:])
        for (index, entry) in Self.entries.enumerated() {
            try await record(entry, index: index)
        }
        await model.load()
        await model.waitForRows()
    }

    // A throwaway clone an agent made and deleted yesterday.
    private func writeClone() async throws {
        let configuration = MachineConfiguration(
            name: "ubuntu-clone-1", cpuCount: 2, memorySize: 4 << 30, diskSize: 32 << 30, network: nil,
            account: GuestAccount(user: "alex"), isEphemeral: true)
        let created = Self.day(16, 40, daysBefore: 1)
        trail.note(
            .event(
                VirtualMachineEvent(
                    sequence: 1, machine: configuration.id, name: configuration.name, date: created, kind: .created),
                configuration))
        try await written(1)
        clock.withLock { $0 = created.addingTimeInterval(30) }
        let machine = AuditMachine(id: configuration.id, name: configuration.name)
        let ticket = try await trail.begin(
            AuditCall(op: "perform", machine: machine), by: Self.claude, tool: AuditToolCall(name: "vm_exec", call: "1")
        )
        await trail.end(ticket, .ok, detail: [:])
        trail.note(
            .event(
                VirtualMachineEvent(
                    sequence: 2, machine: configuration.id, name: configuration.name,
                    date: created.addingTimeInterval(60), kind: .deleted), nil))
        try await written(4)
        clock.withLock { $0 = Self.day(9, 0) }
    }

    // Until `records` more lines than the trail's first are in.
    private func written(_ records: Int) async throws {
        for _ in 0..<500 {
            let lines = store.files.values.reduce(0) { $0 + $1.data.split(separator: UInt8(ascii: "\n")).count }
            if lines >= records + 1 { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("the trail holds fewer than \(records) records")
    }

    private func record(_ entry: Entry, index: Int) async throws {
        clock.withLock { $0 = entry.at }
        let machine = AuditMachine(id: machines[entry.machine], name: entry.machine)
        let isPerson = entry.by.kind == .app
        let tool = isPerson ? nil : AuditToolCall(name: entry.action, call: String(index + 2))
        let ticket = try await trail.begin(
            AuditCall(op: isPerson ? entry.action : "perform", machine: machine), by: entry.by, tool: tool)
        clock.withLock { $0 = entry.at.addingTimeInterval(entry.outcome.result == .failed ? 30 : 1) }
        await trail.end(ticket, entry.outcome, detail: [:])
    }
}
