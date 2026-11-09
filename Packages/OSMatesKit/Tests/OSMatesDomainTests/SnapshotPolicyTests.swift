import Foundation
import OSMatesDomain
import Testing

@Suite struct SnapshotPolicyTests {
    static let hardware = MachineHardware(cpuCount: 2, memorySize: 4 << 30, diskSize: 32 << 30, display: nil)
    static let owner = MachineOwner(processIdentifier: 42, startedAt: Date(timeIntervalSince1970: 1000))

    static func snapshot(
        _ origin: SnapshotOrigin, minute: Int, isKept: Bool = false
    ) -> SnapshotRecord {
        SnapshotRecord(
            name: "s\(minute)", createdAt: Date(timeIntervalSince1970: TimeInterval(minute * 60)),
            includesMemory: false,
            origin: origin, hardware: hardware, isKept: isKept)
    }

    static func session(ended: Bool) -> SnapshotOrigin {
        .agentSession(
            AgentSessionMark(
                clientKey: "k", clientName: "claude-code", session: .process(owner), startedAt: .distantPast,
                endedAt: ended ? .distantPast : nil))
    }

    @Test func standardPolicyKeepsFiveOfEachOrigin() {
        let policy = SnapshotPolicy.standard
        #expect(policy.keep == 5 && policy.beforeReverting && !policy.includesMemory)
        let reverts = (1...7).map { Self.snapshot(.beforeRevert(target: "a", undoing: nil), minute: $0) }
        #expect(policy.prunable(reverts).map(\.name) == ["s1", "s2"])
    }

    // Programs in the guest's snapshots and the saves before their reverts are kept apart (ADR-0131).
    @Test func aGuestRevertNeverPrunesThePersonsOrASessionsSnapshots() {
        var policy = SnapshotPolicy.standard
        policy.keep = 2
        let snapshots =
            [
                Self.snapshot(.beforeRevert(target: "p1", undoing: nil), minute: 1),
                Self.snapshot(Self.session(ended: true), minute: 2),
            ]
            + (3...5).map { Self.snapshot(.beforeGuestRevert(target: "t1"), minute: $0) }
            + (6...8).map { Self.snapshot(.guest(account: "root"), minute: $0) }
        #expect(policy.prunable(snapshots, of: .beforeGuestRevert).map(\.name) == ["s3"])
        #expect(policy.prunable(snapshots, of: .guest).map(\.name) == ["s6"])
        #expect(policy.prunable(snapshots, of: .beforeRevert).isEmpty)
        #expect(Set(policy.prunable(snapshots).map(\.name)) == ["s3", "s6"])
        let kept = snapshots.map {
            $0.name == "s6" ? Self.snapshot(.guest(account: "root"), minute: 6, isKept: true) : $0
        }
        #expect(policy.prunable(kept, of: .guest).isEmpty, "never a kept one")
    }

    // The snapshots agents take are one kind, whichever client took them, apart from the person's and a session's
    // (ADR-0079).
    @Test func keepsTheNewestOfAgentsSnapshotsAndThoseThePersonKeeps() {
        let policy = SnapshotPolicy.standard
        let snapshots =
            [Self.snapshot(.manual, minute: 0), Self.snapshot(Self.session(ended: false), minute: 1)]
            + (2...9).map { minute in
                let client = minute.isMultiple(of: 2) ? "claude-code" : "codex"
                return Self.snapshot(.agent(client: client), minute: minute, isKept: minute == 3)
            }
        #expect(policy.prunable(snapshots, of: .agent).map(\.name) == ["s2", "s4"])
        #expect(policy.prunable(snapshots).map(\.name) == ["s2", "s4"])
        let agent = SnapshotOrigin.agent(client: "codex")
        #expect(agent.isAutomatic && agent.automaticName == nil)
    }

    @Test func prunesOnlyAutomaticSnapshotsOfOneOrigin() {
        var policy = SnapshotPolicy.standard
        policy.keep = 1
        let snapshots =
            (1...3).map { Self.snapshot(.schedule(.hourly), minute: $0) }
            + (4...5).map { Self.snapshot(.beforeRevert(target: "a", undoing: nil), minute: $0) }
        #expect(policy.prunable(snapshots, of: .schedule).map(\.name) == ["s1", "s2"])
        #expect(policy.prunable(snapshots, of: .beforeRevert).map(\.name) == ["s4"])
    }

    @Test func neverPrunesManualOrKeptSnapshots() {
        var policy = SnapshotPolicy.standard
        policy.keep = 1
        let snapshots = [
            Self.snapshot(.manual, minute: 1), Self.snapshot(.manual, minute: 2),
            Self.snapshot(.schedule(.daily), minute: 3, isKept: true), Self.snapshot(.schedule(.daily), minute: 4),
            Self.snapshot(.schedule(.daily), minute: 5),
        ]
        #expect(policy.prunable(snapshots).map(\.name) == ["s4"])
    }

    @Test func neverPrunesTheNewestOfAnOrigin() {
        var policy = SnapshotPolicy.standard
        policy.keep = 1
        let snapshots = [Self.snapshot(.schedule(.hourly), minute: 1)]
        #expect(policy.prunable(snapshots).isEmpty)
    }

    // As the snapshots before reverts and by schedule (ADR-0094).
    @Test func prunesBeforeUpdateSnapshotsBeyondKeep() {
        var policy = SnapshotPolicy.standard
        policy.keep = 2
        let update = SnapshotOrigin.beforeUpdate(
            from: AppBuild(version: "0.2.0", signature: "aaaa1111"),
            to: AppBuild(version: "0.3.0", signature: "bbbb2222"))
        let snapshots =
            [
                Self.snapshot(update, minute: 1), Self.snapshot(update, minute: 2, isKept: true),
                Self.snapshot(update, minute: 3), Self.snapshot(update, minute: 4), Self.snapshot(.manual, minute: 5),
            ] + (6...7).map { Self.snapshot(.beforeRevert(target: "a", undoing: nil), minute: $0) }

        #expect(policy.prunable(snapshots, of: .beforeUpdate).map(\.name) == ["s1"])
        #expect(policy.prunable(snapshots).map(\.name) == ["s1"])
        policy.keep = 1
        #expect(policy.prunable(snapshots, of: .beforeUpdate).map(\.name) == ["s1", "s3"])
        #expect(policy.prunable(snapshots).map(\.name) == ["s6", "s1", "s3"])
    }

    // An agent session's snapshots keep their own count (ADR-0077 point 10).
    @Test func leavesAgentSessionsSnapshotsToTheirOwnRule() {
        var policy = SnapshotPolicy.standard
        policy.keep = 1
        let snapshots = [
            Self.snapshot(Self.session(ended: false), minute: 1), Self.snapshot(Self.session(ended: true), minute: 2),
            Self.snapshot(Self.session(ended: true), minute: 3),
        ]
        #expect(policy.prunable(snapshots).isEmpty)
    }

    @Test func hourlyIsDueAnHourAfterTheLastScheduledSnapshot() {
        let last = Date(timeIntervalSince1970: 10_000)
        let since = Date(timeIntervalSince1970: 0)
        #expect(!SnapshotSchedule.hourly.isDue(lastScheduled: last, runningSince: since, now: last + 3599))
        #expect(SnapshotSchedule.hourly.isDue(lastScheduled: last, runningSince: since, now: last + 3600))
        #expect(!SnapshotSchedule.daily.isDue(lastScheduled: last, runningSince: since, now: last + 3600))
    }

    // An hour counts from the newest scheduled snapshot, not from the machine's start.
    @Test func aRestartDoesNotResetTheSchedule() {
        let last = Date(timeIntervalSince1970: 10_000)
        let restarted = last + 50 * 60
        #expect(SnapshotSchedule.hourly.isDue(lastScheduled: last, runningSince: restarted, now: last + 61 * 60))
        #expect(!SnapshotSchedule.hourly.isDue(lastScheduled: nil, runningSince: restarted, now: last + 61 * 60))
        #expect(SnapshotSchedule.hourly.isDue(lastScheduled: nil, runningSince: restarted, now: restarted + 3600))
    }

    @Test(arguments: [0, 51, -1])
    func keepOutsideOneToFiftyIsRefused(keep: Int) {
        var policy = SnapshotPolicy.standard
        policy.keep = keep
        #expect(throws: SnapshotPolicyError.keepOutOfRange(keep)) { try policy.validate() }
    }

    @Test func noneTakesNothing() {
        let policy = SnapshotPolicy.none
        #expect(!policy.beforeReverting && policy.schedule == .never)
    }

    @Test func neverIsTheDefaultSchedule() {
        #expect(SnapshotPolicy.standard.schedule == .never)
        #expect(!SnapshotSchedule.never.isDue(lastScheduled: nil, runningSince: .distantPast, now: .now))
    }

    static func machine(_ policy: SnapshotPolicy = .standard, isEphemeral: Bool = false) -> MachineConfiguration {
        MachineConfiguration(
            name: "dev", cpuCount: 2, memorySize: 4 << 30, diskSize: 32 << 30, network: nil,
            account: GuestAccount(user: "dat"), isEphemeral: isEphemeral, snapshotPolicy: policy)
    }

    @Test func aRevertSavesTheDisksOrTheWholeMachineByState() {
        let machine = Self.machine()
        #expect(machine.savedBeforeRevert(state: .stopped, pauseReason: nil) == .disk(runningWorkIsLost: false))
        #expect(machine.savedBeforeRevert(state: .failed, pauseReason: nil) == .disk(runningWorkIsLost: false))
        for state in [VirtualMachineState.starting, .running, .stopping] {
            #expect(machine.savedBeforeRevert(state: state, pauseReason: nil) == .disk(runningWorkIsLost: true))
        }
        #expect(machine.savedBeforeRevert(state: .paused, pauseReason: .person) == .disk(runningWorkIsLost: true))
        var memory = SnapshotPolicy.standard
        memory.includesMemory = true
        let saving = Self.machine(memory)
        for state in [VirtualMachineState.starting, .running] {
            #expect(saving.savedBeforeRevert(state: state, pauseReason: nil) == .wholeMachine)
        }
        #expect(saving.savedBeforeRevert(state: .paused, pauseReason: .person) == .wholeMachine)
        #expect(
            saving.savedBeforeRevert(state: .stopping, pauseReason: nil) == .disk(runningWorkIsLost: true),
            "a machine that shuts down is stopped first")
    }

    @Test func aRevertSavesNothingOfAHeldTemporaryOrUnaskedMachine() {
        let full = PauseReason.volumeFull(path: "/Volumes/Data")
        #expect(Self.machine().savedBeforeRevert(state: .paused, pauseReason: full) == .nothing(full))
        #expect(Self.machine(isEphemeral: true).savedBeforeRevert(state: .running, pauseReason: nil) == .notAsked)
        #expect(Self.machine(.none).savedBeforeRevert(state: .stopped, pauseReason: nil) == .notAsked)
        #expect(SavedBeforeRevert.nothing(full).description.contains("is full"))
    }
}

@Suite struct SnapshotOriginTests {
    @Test func manifestRoundTripsOriginHardwareAndKept() throws {
        let mark = AgentSessionMark(
            clientKey: "k", clientName: "claude-code", session: .process(SnapshotPolicyTests.owner),
            startedAt: Date(timeIntervalSince1970: 2000), endedAt: Date(timeIntervalSince1970: 3000))
        let hardware = MachineHardware(
            cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            display: DisplaySpec(width: 2880, height: 1800, scale: 2))
        for origin in [
            SnapshotOrigin.manual, .agentSession(mark), .beforeRevert(target: "clean", undoing: "codex"),
            .schedule(.daily),
        ] {
            let record = SnapshotRecord(
                name: "x", createdAt: Date(timeIntervalSince1970: 5000), includesMemory: true, origin: origin,
                hardware: hardware, isKept: true, networkPath: .direct)
            #expect(try SnapshotRecord.decode(record.encoded()) == record)
        }
    }

    // ADR-0152: a memory snapshot names the disc its saved drive holds.
    @Test func aMemorySnapshotKeepsItsDisc() throws {
        let record = SnapshotRecord(
            name: "x", createdAt: Date(timeIntervalSince1970: 5000), includesMemory: true,
            hardware: SnapshotPolicyTests.hardware, networkPath: .direct, disc: URL(filePath: "/Users/dat/x.iso"))
        let decoded = try SnapshotRecord.decode(record.encoded())
        #expect(decoded == record && decoded.disc == URL(filePath: "/Users/dat/x.iso"))
    }

    @Test func automaticNamesFitOneHundredCharacters() {
        let target = String(repeating: "a", count: 100)
        let name = SnapshotOrigin.beforeRevert(target: target, undoing: nil).automaticName
        #expect(name?.count == 100 && name?.hasPrefix("Before reverting to aaa") == true)
        #expect(SnapshotOrigin.schedule(.hourly).automaticName == "Hourly snapshot")
        #expect(SnapshotOrigin.schedule(.daily).automaticName == "Daily snapshot")
        #expect(SnapshotOrigin.manual.automaticName == nil)
        let mark = AgentSessionMark(
            clientKey: "k", clientName: "claude-code", session: .process(SnapshotPolicyTests.owner), startedAt: .now)
        #expect(
            SnapshotOrigin.agentSession(mark).automaticName
                == SnapshotRecord.sessionName(for: "claude-code", at: mark.startedAt))
    }

    @Test func namesASnapshotBeforeAnUpdateByTheVersionItUpdatesTo() throws {
        let origin = SnapshotOrigin.beforeUpdate(
            from: AppBuild(version: "0.2.0", signature: "aaaa1111", engine: "e1"),
            to: AppBuild(version: "0.3.0", signature: "bbbb2222", engine: "e2"))
        #expect(origin.automaticName == "Before OSMates 0.3.0")
        #expect(origin.kind == .beforeUpdate && origin.isAutomatic)

        let record = SnapshotRecord(
            name: "Before OSMates 0.3.0", createdAt: Date(timeIntervalSince1970: 5000), includesMemory: false,
            origin: origin, hardware: SnapshotPolicyTests.hardware)
        let decoded = try SnapshotRecord.decode(record.encoded())
        #expect(decoded == record)
        guard case .beforeUpdate(let from, let to) = decoded.origin else {
            Issue.record("\(decoded.origin)")
            return
        }
        #expect(from.isIdentical(to: AppBuild(version: "0.2.0", signature: "aaaa1111", engine: "e1")))
        #expect(to.isIdentical(to: AppBuild(version: "0.3.0", signature: "bbbb2222", engine: "e2")))
    }

    // ADR-0114: by the set's name and the minute, within a snapshot name's length; its own kind for retention.
    @Test func namesASnapshotBeforeWindowsDriversByTheSetAndTheMinute() throws {
        let at = Date(timeIntervalSince1970: 1_793_000_000)
        let origin = SnapshotOrigin.beforeDrivers(set: "virtio-win 0.1.302 and WinFsp 2.1", at: at)
        let name = try #require(origin.automaticName)
        #expect(name == SnapshotRecord.driversName(for: "virtio-win 0.1.302 and WinFsp 2.1", at: at))
        #expect(name.hasPrefix("Before Windows drivers virtio-win 0.1.302 and WinFsp 2.1, 20"))
        #expect(name.wholeMatch(of: /Before Windows drivers .+, \d{4}-\d{2}-\d{2} \d{2}:\d{2}/) != nil)
        #expect(origin.kind == .beforeDrivers && origin.isAutomatic)
        let long = SnapshotOrigin.beforeDrivers(set: String(repeating: "v", count: 200), at: at).automaticName
        #expect(long?.count == 100 && long?.contains("…, ") == true)

        let record = SnapshotRecord(
            name: name, createdAt: at, includesMemory: false, origin: origin, hardware: SnapshotPolicyTests.hardware,
            windowsDrivers: .setup(at: at))
        #expect(try SnapshotRecord.decode(record.encoded()) == record)
        let plain = SnapshotRecord(name: "x", includesMemory: false, hardware: SnapshotPolicyTests.hardware)
        #expect(String(decoding: try plain.encoded(), as: UTF8.self).contains("windowsDrivers") == false)
    }

    @Test func prunesBeforeDriversSnapshotsBeyondKeepApartFromOtherKinds() {
        var policy = SnapshotPolicy.standard
        policy.keep = 1
        let drivers = SnapshotOrigin.beforeDrivers(set: "set", at: .distantPast)
        let update = SnapshotOrigin.beforeUpdate(
            from: AppBuild(version: "0.2.0", signature: "aaaa1111"),
            to: AppBuild(version: "0.3.0", signature: "bbbb2222"))
        let snapshots = [
            SnapshotPolicyTests.snapshot(drivers, minute: 1), SnapshotPolicyTests.snapshot(update, minute: 2),
            SnapshotPolicyTests.snapshot(drivers, minute: 3),
            SnapshotPolicyTests.snapshot(drivers, minute: 4, isKept: true),
            SnapshotPolicyTests.snapshot(update, minute: 5),
        ]
        #expect(policy.prunable(snapshots, of: .beforeDrivers).map(\.name) == ["s1"])
        #expect(policy.prunable(snapshots).map(\.name) == ["s2", "s1"])
    }

    @Test func undoingASessionHasItsOwnName() {
        #expect(
            SnapshotOrigin.beforeRevert(target: "Before claude-code", undoing: "claude-code").automaticName
                == "Before undoing claude-code session")
    }

    // The session's mark lives in the origin, which main's `session` reads and writes.
    @Test func theSessionMarkIsTheOrigin() {
        let mark = AgentSessionMark(
            clientKey: "k", clientName: "claude-code", session: .process(SnapshotPolicyTests.owner), startedAt: .now)
        var record = SnapshotRecord(name: "a", includesMemory: false, hardware: SnapshotPolicyTests.hardware)
        record.session = mark
        #expect(record.origin == .agentSession(mark) && record.origin.isAutomatic)
        record.session?.endedAt = .now
        #expect(record.session?.isLive == false)
        record.session = nil
        #expect(record.origin == .manual)
    }

    @Test func contentsAndCaveatAreUnchanged() {
        let hardware = SnapshotPolicyTests.hardware
        #expect(
            SnapshotRecord(name: "a", includesMemory: true, hardware: hardware, networkPath: .direct).contents
                == "memory and disk")
        let crash = SnapshotRecord(name: "a", includesMemory: false, isCrashConsistent: true, hardware: hardware)
        #expect(crash.contents == "disk, as after a power cut" && crash.caveat != nil)
    }

    @Test func findsByIdentifierOrAnOnlyName() throws {
        let hardware = SnapshotPolicyTests.hardware
        let first = SnapshotRecord(name: "Hourly snapshot", includesMemory: false, hardware: hardware)
        let second = SnapshotRecord(name: "Hourly snapshot", includesMemory: false, hardware: hardware)
        let clean = SnapshotRecord(name: "clean", includesMemory: false, hardware: hardware)
        let snapshots = [first, second, clean]
        #expect(try snapshots.find("clean") == clean)
        #expect(try snapshots.find(second.id.uuidString.lowercased()) == second)
        #expect(throws: SnapshotError.ambiguousName("Hourly snapshot", [first.id, second.id])) {
            try snapshots.find("Hourly snapshot")
        }
        #expect(throws: SnapshotError.noSuchSnapshot("gone")) { try snapshots.find("gone") }
    }
}
