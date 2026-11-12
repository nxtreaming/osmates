import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// `auditMachines` from the writer's index: the answer every line would give, without reading a file again, and a start
// that reads only the files it has no summary of (ADR-0098 point 10).
@Suite(.timeLimit(.minutes(1))) struct AuditMachineIndexTests {
    static let person = AuditActor(kind: .cli, session: "600@1")

    let store = FakeAuditStore()
    let heads = FakeAuditHeads()
    let saved = FakeAuditIndexStore()
    let clock = TestClock()

    // Files of about 2 KiB, so a few records each.
    func trail() -> AuditTrail {
        let clock = clock
        return AuditTrail(
            store: store, heads: heads,
            identity: AuditTrail.Identity(build: "abc", version: "1.0", processIdentifier: 4242, account: "dat"),
            retention: AuditRetention(fileSize: 2048), saved: saved, now: { clock.now })
    }

    func reader(_ trail: AuditTrail, machines: AuditMachineIndex? = nil) -> AuditReader {
        AuditReader(
            store: store, heads: heads, snapshot: { await trail.snapshot() }, machines: machines ?? trail.machines,
            now: { [clock] in clock.now }, poll: .milliseconds(10))
    }

    func record(_ op: String, _ machine: AuditMachine?, in trail: AuditTrail) async throws {
        let ticket = try await trail.begin(AuditCall(op: op, machine: machine), by: Self.person, tool: nil)
        await trail.end(ticket, .ok, detail: [:])
    }

    func written(_ records: Int, in trail: AuditTrail) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while (await trail.snapshot().head?.seq ?? 0) < UInt64(records), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await trail.snapshot().head?.seq ?? 0 >= UInt64(records))
    }

    // Machines made, renamed, used by a name alone, deleted and made again, across many files, at the test's time.
    func history(in trail: AuditTrail) async throws {
        await trail.open()
        var count = Int(await trail.snapshot().head?.seq ?? 0)
        var ids: [VirtualMachineID] = []
        for index in 0..<12 {
            var machine = MachineConfiguration(
                name: "m\(index)", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
                account: GuestAccount(user: "dat"))
            machine.isEphemeral = index.isMultiple(of: 3)
            machine.creator = index.isMultiple(of: 2) ? "claude-key" : nil
            trail.note(
                .event(
                    VirtualMachineEvent(
                        sequence: 1, machine: machine.id, name: machine.name, date: clock.now, kind: .created),
                    machine))
            count += 1
            try await written(count, in: trail)
            ids.append(machine.id)
        }
        for round in 0..<6 {
            for (index, id) in ids.enumerated() {
                // By a name alone: the machine an earlier record gave that name.
                try await record("info", AuditMachine(name: "m\(index)"), in: trail)
                if round == 2, index.isMultiple(of: 4) {
                    try await record("rename", AuditMachine(id: id, name: "renamed-\(index)"), in: trail)
                    try await record("info", AuditMachine(name: "renamed-\(index)"), in: trail)
                }
                if round == 4, index.isMultiple(of: 5) {
                    // The head before the note: its own task may write it at once.
                    count = Int(await trail.snapshot().head?.seq ?? 0) + 1
                    trail.note(
                        .event(
                            VirtualMachineEvent(
                                sequence: 2, machine: id, name: "m\(index)", date: clock.now, kind: .deleted), nil))
                    try await written(count, in: trail)
                }
                try await record("screenshot", AuditMachine(id: id), in: trail)
            }
            try await record("info", AuditMachine(name: "never-made"), in: trail)
        }
        // Made again after its deletion.
        var again = MachineConfiguration(
            name: "m0", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "dat"))
        again.id = ids[0]
        count = Int(await trail.snapshot().head?.seq ?? 0) + 1
        trail.note(
            .event(
                VirtualMachineEvent(sequence: 3, machine: ids[0], name: "m0", date: clock.now, kind: .created), again))
        try await written(count, in: trail)
    }

    // What reading every line in seq order finds, as `auditMachines` did before the index.
    static func scan(_ files: [AuditFile]) -> [AuditedMachine] {
        var machines: [VirtualMachineID: AuditedMachine] = [:]
        var ids: [String: VirtualMachineID] = [:]
        for file in files {
            for line in AuditLine.lines(of: file.data).lines {
                guard case .success(let parsed) = AuditLine.parse(line) else { continue }
                let record = parsed.record
                guard let id = record.machine?.id ?? record.machine?.name.flatMap({ ids[$0] }) else { continue }
                var machine = machines[id] ?? AuditedMachine(id: id)
                machine.records += 1
                if let name = record.machine?.name {
                    ids[name] = id
                    if !machine.names.contains(name) {
                        machine.names.append(name)
                    }
                }
                if record.type == .event, record.op == "created" {
                    machine.created = record.time
                    machine.origin = record.detail["origin"]?.string
                    machine.isEphemeral = record.detail["ephemeral"]?.bool ?? false
                    machine.creator = record.detail["creator"]?.string
                    machine.deleted = nil
                } else if record.type == .event, record.op == "deleted" {
                    machine.deleted = record.time
                }
                machines[id] = machine
            }
        }
        return machines.values.sorted { ($0.created ?? "", $0.id.description) < ($1.created ?? "", $1.id.description) }
    }

    @Test func answersAsReadingEveryLineWouldWithoutReadingAFile() async throws {
        let trail = trail()
        try await history(in: trail)
        #expect(store.names.count > 20, "\(store.names.count) files")
        let expected = Self.scan(store.auditFiles)
        #expect(expected.count == 12)
        store.resetReads()
        let machines = try await reader(trail).auditMachines()
        #expect(machines == expected)
        #expect(store.bytesRead.isEmpty, "\(store.bytesRead)")
    }

    // Without the writer's index, a reader reads each closed file once and the one being written each time.
    @Test func aReaderAloneReadsEachClosedFileOnce() async throws {
        let trail = trail()
        try await history(in: trail)
        let reader = reader(trail, machines: AuditMachineIndex(store: store))
        #expect(try await reader.auditMachines() == Self.scan(store.auditFiles))
        try await record("info", AuditMachine(name: "m1"), in: trail)
        #expect(try await reader.auditMachines() == Self.scan(store.auditFiles))
        store.resetReads()
        #expect(try await reader.auditMachines() == Self.scan(store.auditFiles))
        let current = try #require(store.current)
        #expect(Set(store.bytesRead.keys) == [current])
    }

    // Before its trail opens, as while an older osmatesd still writes, the index keeps no summary of the newest file:
    // each request reads it as it is then.
    @Test func beforeItsTrailOpensTheNewestFileIsReadForEachRequest() async throws {
        let first = trail()
        try await history(in: first)
        let second = trail()
        let reader = reader(second)
        #expect(try await reader.auditMachines() == Self.scan(store.auditFiles))
        let head = Int(await first.snapshot().head?.seq ?? 0)
        try await record("info", AuditMachine(name: "m1"), in: first)
        try await written(head + 2, in: first)
        #expect(try await reader.auditMachines() == Self.scan(store.auditFiles))
        await first.close()
        await second.open()
        #expect(try await reader.auditMachines() == Self.scan(store.auditFiles))
    }

    // A file closed without a summary, as after a crash, is read once at the next start; the closed ones are not. A
    // file the index reads is saved, so each save past a file's first is a read.
    @Test func aStartReadsOnlyTheFilesWithoutASummary() async throws {
        let first = trail()
        try await history(in: first)
        let crashed = try #require(store.current)
        #expect(saved.saved.count == store.names.count - 1 && saved.saved[crashed] == nil)
        let second = trail()
        await second.open()
        #expect(try await reader(second).auditMachines() == Self.scan(store.auditFiles))
        #expect(saved.saved[crashed] != nil)
        #expect(saved.saves.values.allSatisfy { $0 == 1 }, "\(saved.saves)")
        await second.close()
        let third = trail()
        await third.open()
        store.resetReads()
        #expect(try await reader(third).auditMachines() == Self.scan(store.auditFiles))
        #expect(saved.saves.values.allSatisfy { $0 == 1 }, "\(saved.saves)")
        #expect(store.bytesRead.isEmpty, "\(store.bytesRead)")
    }

    // A summary that no longer matches its file's length and last hash is read again.
    @Test func aSummaryOfAChangedFileIsReadAgain() async throws {
        let first = trail()
        try await history(in: first)
        await first.close()
        let changed = try #require(store.names.dropLast().first)
        var summary = try #require(saved.saved[changed])
        summary.size = (summary.size ?? 0) + 1
        saved.set(summary, of: changed)
        let second = trail()
        await second.open()
        #expect(try await reader(second).auditMachines() == Self.scan(store.auditFiles))
        #expect(saved.saves[changed] == 2)
        #expect(saved.saves.filter { $0.key != changed }.values.allSatisfy { $0 == 1 }, "\(saved.saves)")
    }

    // Retention's removal takes the file's summary with it.
    @Test func aRemovedFileTakesItsSummary() async throws {
        let trail = trail()
        try await history(in: trail)
        let oldest = try #require(store.names.first)
        #expect(saved.saved[oldest] != nil)
        clock.advance(minutes: 91 * 24 * 60)
        try await record("info", AuditMachine(name: "m1"), in: trail)
        try await eventually { !store.names.contains(oldest) }
        #expect(saved.saved[oldest] == nil)
        #expect(try await reader(trail).auditMachines() == Self.scan(store.auditFiles))
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }
}
