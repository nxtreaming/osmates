import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// Agents' leases and the snapshot each session starts with (ADR-0077 points 9 and 10).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorLeaseTests {
    // Launches pass `hold`'s check until a test closes it.
    let hold: LaunchHold
    let world: AgentWorld

    init() {
        let hold = LaunchHold()
        self.hold = hold
        world = AgentWorld(
            gate: UpdateGate(check: {
                await hold.pass()
                return false
            }))
    }

    var supervisor: VirtualMachineSupervisor { world.supervisor }

    func holder(_ process: Int32 = 500, client: String = "claude") -> LeaseHolder {
        world.processes.run(process, startedAt: Date(timeIntervalSince1970: Double(process)), parent: 1)
        let session = world.processes.owner(process) ?? MachineOwner(processIdentifier: process, startedAt: .now)
        return LeaseHolder(session: .process(session), clientKey: client, name: client, displayName: "“\(client)”")
    }

    func sessionSnapshots(_ machine: MachineConfiguration) async throws -> [SnapshotRecord] {
        try await supervisor.snapshots(of: machine.name, includingReclaimableBytes: false).map(\.record).filter {
            $0.session != nil
        }
    }

    @Test func aSessionStartsWithAFlushedSnapshot() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let holder = holder()

        _ = try await supervisor.takeControl(of: machine.id, for: holder)

        let snapshots = try await sessionSnapshots(machine)
        #expect(snapshots.count == 1)
        #expect(snapshots.first?.session?.session == holder.session && snapshots.first?.session?.isLive == true)
        #expect(snapshots.first?.name.hasPrefix("Before claude, ") == true)
        #expect(snapshots.first?.isCrashConsistent == false && snapshots.first?.includesMemory == false)
    }

    // The session's snapshot needs the room of any snapshot (ADR-0073).
    @Test func aSessionsFirstLeaseNeedsRoomForItsSnapshot() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        await world.store.setVolume(LibraryVolume(name: "Macintosh HD", available: 40 << 30, free: 5 << 30))

        await #expect(
            throws: ServiceError.insufficientSpace(
                needed: 6 << 30, available: 5 << 30, volume: "Macintosh HD", purpose: .snapshot)
        ) {
            try await supervisor.takeControl(of: machine.id, for: holder())
        }
        #expect(try await sessionSnapshots(machine).isEmpty)
    }

    @Test func aLaterLeaseOfTheSameSessionTakesNone() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let holder = holder()
        _ = try await supervisor.takeControl(of: machine.id, for: holder)
        try await supervisor.releaseControl(of: machine.id, by: holder.session)

        _ = try await supervisor.takeControl(of: machine.id, for: holder)

        #expect(try await sessionSnapshots(machine).count == 1)
    }

    // Undo then goes back to before the new lease, not past what the person did after ending the session.
    @Test(arguments: [false, true]) func aSessionThePersonEndedTakesANewSnapshot(undoes: Bool) async throws {
        let machine = try await world.machine()
        let holder = holder()
        _ = try await supervisor.takeControl(of: machine.id, for: holder)
        if undoes {
            try await world.undoAgentSession(of: "dev")
        } else {
            _ = try await supervisor.control(.end, of: "dev")
        }

        _ = try await supervisor.takeControl(of: machine.id, for: holder)

        let snapshots = try await sessionSnapshots(machine)
        #expect(snapshots.map { $0.session?.isLive } == [false, true])
        #expect(snapshots.allSatisfy { $0.session?.session == holder.session })
        try await world.undoAgentSession(of: "dev")
        #expect(await world.store.reverts.last?.snapshot == snapshots.last?.id)
    }

    @Test func aFailedSnapshotRefusesTheLease() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let refusal = ServiceError.machinePaused(machine.name, "the volume holding disk.img is full")
        world.control.snapshotRefusal = refusal

        await #expect(throws: refusal) { try await supervisor.takeControl(of: machine.id, for: holder()) }

        #expect(try await supervisor.info(of: "dev").control == nil)
    }

    @Test func aStartingMachineIsWaitedFor() async throws {
        let machine = try await world.machine()
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: world.control)
        let holder = holder()
        let lease = Task { try await supervisor.takeControl(of: machine.id, for: holder) }
        try await Task.sleep(for: .milliseconds(100))

        try await supervisor.report(.running, detail: nil, for: machine.id)

        #expect(try await lease.value.holder == holder)
        #expect(try await sessionSnapshots(machine).count == 1)
    }

    @Test func keepsTheLastThreeAndEveryLiveSessionsSnapshot() async throws {
        let machine = try await world.machine()
        let live = holder(500)
        _ = try await supervisor.takeControl(of: machine.id, for: live)
        try await supervisor.releaseControl(of: machine.id, by: live.session)
        for process in Int32(501)...Int32(504) {
            let ended = holder(process)
            _ = try await supervisor.takeControl(of: machine.id, for: ended)
            try await supervisor.releaseControl(of: machine.id, by: ended.session)
            world.processes.exit(process)
            try await eventually(timeout: .seconds(10)) {
                try await sessionSnapshots(machine).first { $0.session?.session == ended.session }?.session?.isLive
                    == false
            }
        }
        try await eventually(timeout: .seconds(10)) {
            try await sessionSnapshots(machine).filter { $0.session?.isLive == true }.count == 1
        }

        let kept = try await sessionSnapshots(machine)
        #expect(kept.count == 4)
        #expect(kept.contains { $0.session?.session == live.session })
    }

    @Test func theWorkerShowsTheLease() async throws {
        let machine = try await world.machine()
        try await world.run(machine)

        let lease = try await supervisor.takeControl(of: machine.id, for: holder())

        #expect(world.control.begunControls == [ControlState(lease, canUndo: true)])
    }

    @Test func thePersonsInputPausesTheLease() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let holder = holder()
        _ = try await supervisor.takeControl(of: machine.id, for: holder)

        try await supervisor.record(.personTookControl, for: machine.id)

        let lease = try #require(try await supervisor.info(of: "dev").control)
        #expect(lease.isPaused)
        #expect(world.control.shownControls.last??.isPaused == true)
        await #expect(throws: ServiceError.self) { try await supervisor.takeControl(of: machine.id, for: holder) }
    }

    @Test func aLeaseStartsPausedWhenTheWorkerSawInput() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        world.control.personUsedWindowRecently()

        do {
            _ = try await supervisor.takeControl(of: machine.id, for: holder())
            Issue.record("The lease starts as the agent's.")
        } catch ServiceError.controlPausedByPerson {
        }
        #expect(try await supervisor.info(of: "dev").control?.isPaused == true)
    }

    @Test func aRejoiningWorkerKeepsItsLease() async throws {
        let machine = try await world.machine()
        let holder = holder()
        let lease = MachineLease(machine: machine.id, holder: holder, acquiredAt: .now)
        let spec = try await world.library.startSpec(for: machine)

        let assignment = try await supervisor.rejoin(
            MachineAssignment(spec: spec, control: lease), state: .running, worker: 7, control: world.control)

        #expect(assignment.control == lease)
        #expect(try await supervisor.info(of: "dev").control == lease)
    }

    @Test func aLeaseOfAnEndedSessionEndsOnRejoin() async throws {
        let machine = try await world.machine()
        let gone = LeaseHolder(
            session: .process(MachineOwner(processIdentifier: 999, startedAt: .now)), clientKey: "c", name: "c",
            displayName: "c")
        let spec = try await world.library.startSpec(for: machine)

        let assignment = try await supervisor.rejoin(
            MachineAssignment(spec: spec, control: MachineLease(machine: machine.id, holder: gone, acquiredAt: .now)),
            state: .running, worker: 7, control: world.control)

        #expect(assignment.control == nil)
    }

    @Test func undoRevertsToTheLatestSessionSnapshotAndEndsTheSession() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let holder = holder()
        _ = try await supervisor.takeControl(of: machine.id, for: holder)
        let snapshot = try #require(try await sessionSnapshots(machine).first)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)

        try await world.undoAgentSession(of: "dev")

        #expect(await world.store.reverts.last?.snapshot == snapshot.id)
        #expect(try await supervisor.info(of: "dev").control == nil)
        #expect(try await sessionSnapshots(machine).first?.session?.isLive == false)
    }

    // The newer of two sessions' snapshots, not a later snapshot an agent named after its id.
    @Test func undoGoesBackToTheLatestSessionsSnapshot() async throws {
        let machine = try await world.machine()
        let first = holder(500)
        _ = try await supervisor.takeControl(of: machine.id, for: first)
        try await supervisor.releaseControl(of: machine.id, by: first.session)
        let second = holder(501)
        _ = try await supervisor.takeControl(of: machine.id, for: second)
        let latest = try #require(try await sessionSnapshots(machine).last)
        #expect(latest.session?.session == second.session)
        _ = try await supervisor.createSnapshot(of: "dev", named: latest.id.uuidString, includingMemory: false)

        try await world.undoAgentSession(of: "dev")

        #expect(await world.store.reverts.last?.snapshot == latest.id)
    }

    // A second session's snapshot taken after the person confirmed the first's (ADR-0077 point 10).
    @Test func undoRefusesASnapshotThatIsNoLongerTheLatest() async throws {
        let machine = try await world.machine()
        let first = holder(500)
        _ = try await supervisor.takeControl(of: machine.id, for: first)
        let confirmed = try #require(try await sessionSnapshots(machine).last)
        try await supervisor.releaseControl(of: machine.id, by: first.session)
        let second = holder(501)
        _ = try await supervisor.takeControl(of: machine.id, for: second)
        let latest = try #require(try await sessionSnapshots(machine).last)
        #expect(latest.id != confirmed.id)

        await #expect(throws: ServiceError.sessionSnapshotChanged(machine: "dev", latest: latest.name)) {
            try await supervisor.undoAgentSession(of: "dev", expecting: confirmed.id)
        }

        #expect(await world.store.reverts.isEmpty)
        #expect(try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).count == 2)
        #expect(try await supervisor.info(of: "dev").control?.holder == second)
        _ = try await supervisor.undoAgentSession(of: "dev", expecting: latest.id)
        #expect(await world.store.reverts.last?.snapshot == latest.id)
        #expect(try await supervisor.info(of: "dev").control == nil)
    }

    // The undo holds the machine from its check: a session that would start while it reverts is refused and takes no
    // snapshot, so the undo goes back to the one the person confirmed.
    @Test func noSessionStartsWhileAnUndoReverts() async throws {
        let machine = try await world.machine()
        try await world.run(machine, worker: 8)
        let first = holder(500)
        _ = try await supervisor.takeControl(of: machine.id, for: first)
        let confirmed = try #require(try await sessionSnapshots(machine).last)
        try await supervisor.releaseControl(of: machine.id, by: first.session)
        await hold.close(atCheck: 1)
        let undo = Task { try await supervisor.undoAgentSession(of: "dev", expecting: confirmed.id) }
        try await eventually(timeout: .seconds(10)) { await hold.waiting > 0 }

        await #expect(throws: ServiceError.machineBeingReverted("dev")) {
            try await supervisor.takeControl(of: machine.id, for: holder(501))
        }

        #expect(try await sessionSnapshots(machine).map(\.id) == [confirmed.id])
        await hold.open()
        try await eventually(timeout: .seconds(10)) { world.control.powerOffCount == 1 }
        world.launcher.exit(8)
        _ = try await undo.value
        #expect(await world.store.reverts.last?.snapshot == confirmed.id)
        #expect(try await supervisor.info(of: "dev").control == nil)
    }

    // A session snapshot under way when the person confirms the undo is waited for, and then refuses it.
    @Test func anUndoWaitsForASessionSnapshotUnderWay() async throws {
        let machine = try await world.machine()
        let first = holder(500)
        _ = try await supervisor.takeControl(of: machine.id, for: first)
        let confirmed = try #require(try await sessionSnapshots(machine).last)
        try await supervisor.releaseControl(of: machine.id, by: first.session)
        await world.store.holdStaging()
        let second = holder(501)
        let start = Task { try await supervisor.takeControl(of: machine.id, for: second) }
        try await eventually(timeout: .seconds(10)) { await world.store.heldStagingCount == 1 }
        let lookups = await world.store.listings
        let undo = Task { try await supervisor.undoAgentSession(of: "dev", expecting: confirmed.id) }
        try await eventually(timeout: .seconds(10)) { await world.store.listings > lookups }

        await world.store.releaseStaging()

        _ = try await start.value
        let latest = try #require(try await sessionSnapshots(machine).last)
        #expect(latest.session?.session == second.session)
        await #expect(throws: ServiceError.sessionSnapshotChanged(machine: "dev", latest: latest.name)) {
            try await undo.value
        }
        #expect(await world.store.reverts.isEmpty)
        #expect(try await supervisor.snapshots(of: "dev", includingReclaimableBytes: false).count == 2)
        #expect(try await supervisor.info(of: "dev").control?.holder == second)
    }

    // The machine is saved before the session ends, so a save that fails leaves the session and the disks as they were
    // (ADR-0079).
    @Test func anUndoWhoseSaveFailsKeepsTheSession() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let holder = holder()
        _ = try await supervisor.takeControl(of: machine.id, for: holder)
        world.control.snapshotRefusal = .snapshotFailed("the guest did not flush")

        await #expect(throws: ServiceError.self) { try await world.undoAgentSession(of: "dev") }

        #expect(await world.store.reverts.isEmpty)
        #expect(try await supervisor.info(of: "dev").control?.holder == holder)
        #expect(try await sessionSnapshots(machine).first?.session?.isLive == true)
    }

    // As a revert: turned off without its guest's shutdown (ADR-0064 point 20).
    @Test func undoTurnsOffAndStartsARunningMachine() async throws {
        let machine = try await world.machine()
        try await world.run(machine, worker: 8)
        _ = try await supervisor.takeControl(of: machine.id, for: holder())
        let snapshot = try #require(try await sessionSnapshots(machine).first)

        let undo = Task { try await world.undoAgentSession(of: "dev") }
        try await eventually(timeout: .seconds(10)) { world.control.powerOffCount == 1 }
        world.launcher.exit(8)

        #expect(try await undo.value.status.state == .starting)
        #expect(world.control.stopCount == 0, "the guest is not asked")
        #expect(await world.store.reverts.last?.snapshot == snapshot.id)
        #expect(world.launcher.launched == [machine.id, machine.id])
    }

    // End Session and Undo make the client ask the person before its next change.
    @Test(arguments: [false, true]) func endingOrUndoingMakesTheNextChangeAsk(undoes: Bool) async throws {
        let machine = try await world.machine()
        try await world.grant([.snapshots], on: .machine("dev"))
        let gate = world.gate(try await world.session())
        _ = try await gate.createSnapshot(of: "dev", named: "mine", includingMemory: false)

        if undoes {
            try await world.undoAgentSession(of: "dev")
        } else {
            _ = try await supervisor.control(.end, of: "dev")
        }

        let ticket = try await world.ticket {
            _ = try await gate.createSnapshot(of: "dev", named: "again", includingMemory: false)
        }
        #expect(try await world.question(ticket).subject == .useAgain(machine: machine.id, name: "dev"))
    }

    @Test func aStoppedMachineKeepsItsLease() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let holder = holder()
        _ = try await supervisor.takeControl(of: machine.id, for: holder)

        try await supervisor.report(.stopped, detail: nil, for: machine.id)

        #expect(try await supervisor.info(of: "dev").control?.holder == holder)
    }

    @Test func deletingAMachineNeedsAndEndsItsLease() async throws {
        let machine = try await world.machine()
        _ = try await supervisor.takeControl(of: machine.id, for: holder(), takingSnapshot: false)

        try await supervisor.deleteMachine(named: "dev")

        let events = try await supervisor.events(after: nil, of: machine.id.description, waiting: .zero)
        #expect(events.contains { $0.kind == .controlEnded(holder: "“claude”", reason: .machineDeleted) })
    }

    @Test func leaseChangesAreEvents() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let holder = holder()
        _ = try await supervisor.takeControl(of: machine.id, for: holder)
        _ = try await supervisor.control(.pause, of: "dev")
        _ = try await supervisor.control(.resume, of: "dev")
        _ = try await supervisor.control(.end, of: "dev")

        let kinds = try await supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
        #expect(
            kinds.filter {
                switch $0 {
                case .controlStarted, .controlPaused, .controlResumed, .controlEnded: true
                default: false
                }
            } == [
                .controlStarted(holder: "“claude”"), .controlPaused(holder: "“claude”"),
                .controlResumed(holder: "“claude”"), .controlEnded(holder: "“claude”", reason: .endedByPerson),
            ])
    }

    @Test func aSessionsExitEndsItsLease() async throws {
        let machine = try await world.machine()
        _ = try await supervisor.takeControl(of: machine.id, for: holder())

        world.processes.exit(500)

        try await eventually(timeout: .seconds(10)) { try await supervisor.info(of: "dev").control == nil }
        #expect(try await sessionSnapshots(machine).first?.session?.isLive == false)
        try await eventually(timeout: .seconds(10)) {
            let kinds = try await supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
            guard let ended = kinds.lastIndex(of: .controlEnded(holder: "“claude”", reason: .sessionEnded)) else {
                return false
            }
            return kinds[ended...].contains(.snapshotsChanged)
        }
    }

    func controlKinds() async throws -> [VirtualMachineEvent.Kind] {
        try await supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind).filter {
            switch $0 {
            case .controlStarted, .controlPaused, .controlResumed, .controlEnded: true
            default: false
            }
        }
    }

    // ADR-0074 point 15: the session's end while the window is told of its lease fails the input.
    @Test func aLeaseWhoseSessionEndsWhileTheWindowIsToldIsNotUsed() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        try await world.grant([.input], on: .machine("dev"))
        let gate = world.gate(try await world.session())
        world.control.hang("beginControl")
        let input = Task { try await gate.perform([.press(Keystroke(.shift))], on: machine.id, by: .agent, frame: nil) }
        try await eventually(timeout: .seconds(10)) { world.control.held("beginControl") == 1 }

        world.processes.exit(500)
        try await eventually(timeout: .seconds(10)) { try await supervisor.info(of: "dev").control == nil }
        world.control.answer("beginControl")

        await #expect(throws: ServiceError.controlEnded(machine: "dev", interruptedInput: false)) {
            try await input.value
        }
        #expect(world.control.performers.isEmpty)
        try await eventually(timeout: .seconds(10)) { world.control.controlMessages.last == .show(nil) }
        let messages = world.control.controlMessages
        guard case .begin? = messages.first, messages.count == 2 else {
            Issue.record("\(messages)")
            return
        }
        let kinds = try await controlKinds()
        guard kinds.count == 2, case .controlStarted = kinds[0], case .controlEnded(_, .sessionEnded) = kinds[1] else {
            Issue.record("\(kinds)")
            return
        }
    }

    // The snapshot the start took ends with the session that took it.
    @Test func aSessionThatEndsDuringItsSnapshotTakesNoLease() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        world.control.hang("snapshot")
        let start = Task { try await supervisor.takeControl(of: machine.id, for: holder()) }
        try await eventually(timeout: .seconds(10)) { world.control.held("snapshot") == 1 }

        world.processes.exit(500)
        try await eventually(timeout: .seconds(10)) { try await supervisor.info(of: "dev").control == nil }
        world.control.answer("snapshot")

        await #expect(throws: ServiceError.controlEnded(machine: "dev", interruptedInput: false)) {
            try await start.value
        }
        #expect(world.control.begunControls.isEmpty)
        #expect(try await controlKinds().allSatisfy { if case .controlStarted = $0 { false } else { true } })
        let snapshots = try await sessionSnapshots(machine)
        #expect(snapshots.count == 1 && snapshots.first?.session?.endedAt != nil, "\(snapshots)")
    }

    @Test func anEndSessionDuringTheSnapshotEndsTheSnapshotItTook() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        world.control.hang("snapshot")
        let start = Task { try await supervisor.takeControl(of: machine.id, for: holder()) }
        try await eventually(timeout: .seconds(10)) { world.control.held("snapshot") == 1 }

        _ = try await supervisor.control(.end, of: "dev")
        world.control.answer("snapshot")

        await #expect(throws: ServiceError.controlEnded(machine: "dev", interruptedInput: false)) {
            try await start.value
        }
        let snapshots = try await sessionSnapshots(machine)
        #expect(snapshots.count == 1 && snapshots.first?.session?.isLive == false, "\(snapshots)")
    }

    // The session goes on after its own release, so Undo still goes back to before it.
    @Test func aReleaseDuringTheSnapshotKeepsItLive() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let holder = holder()
        world.control.hang("snapshot")
        let start = Task { try await supervisor.takeControl(of: machine.id, for: holder) }
        try await eventually(timeout: .seconds(10)) { world.control.held("snapshot") == 1 }

        try await supervisor.releaseControl(of: machine.id, by: holder.session)
        world.control.answer("snapshot")

        await #expect(throws: ServiceError.controlEnded(machine: "dev", interruptedInput: false)) {
            try await start.value
        }
        #expect(try await sessionSnapshots(machine).map { $0.session?.isLive } == [true])
        _ = try await supervisor.takeControl(of: machine.id, for: holder)
        #expect(try await sessionSnapshots(machine).count == 1, "the session's next lease takes none")
        #expect(world.control.snapshots.count == 1)
    }

    // ADR-0074 point 15: a waiting session's lease reaches the window after the release before it.
    @Test func controlMessagesReachTheWorkerInOrder() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let first = holder(500)
        let second = holder(501, client: "codex")
        _ = try await supervisor.takeControl(of: machine.id, for: first)
        world.control.hang("showControl")
        let release = Task { try await supervisor.releaseControl(of: machine.id, by: first.session) }
        try await eventually(timeout: .seconds(10)) { world.control.held("showControl") == 1 }

        let input = Task {
            _ = try await supervisor.takeControl(of: machine.id, for: second)
            try await supervisor.perform(
                [.press(Keystroke(.shift))], on: machine.id, by: .agent, origin: .agent, frame: nil)
        }
        try await eventually(timeout: .seconds(10)) {
            try await controlKinds().contains(.controlStarted(holder: "“codex”"))
        }
        world.control.answer("showControl")

        try await release.value
        try await input.value
        let messages = world.control.controlMessages.dropFirst()
        guard messages.count == 2, messages.first == .show(nil), case .begin(let state)? = messages.last else {
            Issue.record("\(messages)")
            return
        }
        #expect(state.lease.holder == second)
        #expect(world.control.performers == [.agent])
    }

    // ADR-0074 point 15: the lease's expiry reaches the window before the next session's lease, which it would hide.
    @Test func anExpiryReachesTheWorkerBeforeTheNextLease() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let first = holder(500)
        let second = holder(501, client: "codex")
        let spec = try await world.library.startSpec(for: machine)
        let old = Date.now.addingTimeInterval(-Double(MachineLease.defaultMinutes + 1) * 60)
        world.control.hang("showControl")
        _ = try await supervisor.rejoin(
            MachineAssignment(spec: spec, control: MachineLease(machine: machine.id, holder: first, acquiredAt: old)),
            state: .running, worker: 7, control: world.control)
        try await eventually(timeout: .seconds(10)) { world.control.held("showControl") == 1 }

        let input = Task {
            _ = try await supervisor.takeControl(of: machine.id, for: second)
            try await supervisor.perform(
                [.press(Keystroke(.shift))], on: machine.id, by: .agent, origin: .agent, frame: nil)
        }
        try await eventually(timeout: .seconds(10)) {
            try await controlKinds().contains(.controlStarted(holder: "“codex”"))
        }
        world.control.answer("showControl")

        try await input.value
        let messages = world.control.controlMessages
        guard messages.count == 2, messages.first == .show(nil), case .begin(let state)? = messages.last else {
            Issue.record("\(messages)")
            return
        }
        #expect(state.lease.holder == second)
        #expect(world.control.performers == [.agent])
    }

    // ADR-0074 point 15: a pause during the snapshot reaches the window, and the input does not act.
    @Test func aPauseDuringTheSnapshotStopsTheInputThatTookTheLease() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        try await world.grant([.input], on: .machine("dev"))
        let gate = world.gate(try await world.session())
        world.control.hang("snapshot")
        let input = Task { try await gate.perform([.press(Keystroke(.shift))], on: machine.id, by: .agent, frame: nil) }
        try await eventually(timeout: .seconds(10)) { world.control.held("snapshot") == 1 }

        _ = try await supervisor.control(.pause, of: "dev")
        world.control.answer("snapshot")

        do {
            try await input.value
            Issue.record("The input acted on a paused lease.")
        } catch ServiceError.controlPausedByPerson(_, _, let interruptedInput) {
            #expect(!interruptedInput)
        }
        #expect(world.control.performers.isEmpty)
        let messages = world.control.controlMessages
        #expect(messages.contains { if case .begin = $0 { true } else { false } }, "\(messages)")
        for message in messages {
            switch message {
            case .begin(let state): #expect(state.isPaused, "\(messages)")
            case .show(let state): #expect(state?.isPaused == true, "\(messages)")
            }
        }
        #expect(try await supervisor.info(of: "dev").control?.isPaused == true)
        let kinds = try await controlKinds()
        let started = kinds.firstIndex { if case .controlStarted = $0 { true } else { false } }
        let paused = kinds.lastIndex { if case .controlPaused = $0 { true } else { false } }
        #expect((started ?? .max) < (paused ?? .min), "\(kinds)")
    }

    // A killed session's late first request takes no snapshot, which Undo would go back to.
    @Test func aSessionThatEndedBeforeItsLeaseTakesNoSnapshot() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        let holder = holder()
        world.processes.exit(500)
        await world.store.holdListings()
        let start = Task { try await supervisor.takeControl(of: machine.id, for: holder) }
        try await eventually(timeout: .seconds(10)) { world.control.controlMessages == [.show(nil)] }

        await world.store.releaseListings()

        await #expect(throws: ServiceError.controlEnded(machine: "dev", interruptedInput: false)) {
            try await start.value
        }
        #expect(world.control.snapshots.isEmpty)
        #expect(try await sessionSnapshots(machine).isEmpty)
        #expect(try await supervisor.info(of: "dev").control == nil)
    }
}
