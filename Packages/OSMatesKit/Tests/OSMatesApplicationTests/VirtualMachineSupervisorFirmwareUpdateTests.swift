import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

// ADR-0172: a stopped Windows machine's firmware.fd is swapped between a BitLocker suspension for one start and the
// resume on the new firmware, after a snapshot that holds the old one; a step Windows cannot take changes nothing.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorFirmwareUpdateTests {
    let world = UpdateWorld()
    // One Windows install across the job's boots: its BitLocker volume stays from one run to the next.
    let guest = FakeGuestAgent()
    let boots = Locked<[[WindowsBootWait]]>([])
    // Set, every launch after the first stop fails with it.
    let launchFailureAfterAStop = Locked<ServiceError?>(nil)

    static let old = FirmwareFile(size: FirmwareUpdate.codeSize, sha256: String(repeating: "a", count: 64))
    static let new = FirmwareFile(size: FirmwareUpdate.codeSize, sha256: String(repeating: "b", count: 64))
    static let newBuild = "2025.02-8+deb13u2"
    static var newCode: URL { FakeImageProvider.firmware(.edk2SecureBoot, version: newBuild).code }
    static let encrypted = BitLockerStatus(present: true, conversion: 1, protection: 1, tpmProtector: true)

    func windows(_ change: (inout MachineConfiguration) -> Void = { _ in }) async throws -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1600, height: 900), account: GuestAccount(user: "me"),
            lastBuild: FakeInstalledApp.a, windowsDrivers: .setup())
        machine.firmware = FirmwareRecord(version: "2025.02-8+deb13u1", sha256: Self.old.sha256)
        change(&machine)
        try await world.store.update(machine)
        await world.store.setFirmware(Self.old, of: machine.id)
        await world.store.setFirmwareFile(Self.new, at: Self.newCode)
        await world.images.setFirmwareVersion(Self.newBuild)
        guest.bitLockerVolume = Self.encrypted
        return machine
    }

    // Each launch checks in over the same guest and runs, starting Windows once; each stop or power off ends the run.
    // A boot ends as `boots` says in turn, else with the agent's answer.
    func runsWindows(_ machine: MachineConfiguration) -> Task<Void, any Error> {
        let (world, guest, boots, launchFailure) = (world, guest, boots, launchFailureAfterAStop)
        return Task {
            var seen = 0
            while !Task.isCancelled {
                if world.launcher.launched.count > seen {
                    seen += 1
                    let worker = world.launcher.nextWorker
                    world.launcher.nextWorker = worker + 1
                    let control = FakeMachineControl(guest: guest)
                    control.endWindowsBoots(boots.withLock { $0.isEmpty ? [] : $0.removeFirst() })
                    let ends: @Sendable () throws -> Void = {
                        if let failure = launchFailure.withLock({ $0 }) {
                            world.launcher.fail(with: failure)
                        }
                        Task {
                            try? await world.supervisor.report(
                                WorkerReport(.stopped, worker: worker, endsWorker: true), for: machine.id)
                            world.launcher.exit(worker)
                        }
                    }
                    control.onStop = ends
                    control.onPowerOff = ends
                    guest.restartsWindows()
                    _ = try? await world.supervisor.checkIn(machine.id, worker: worker, control: control)
                    try? await world.supervisor.report(WorkerReport(.running, worker: worker), for: machine.id)
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    func update(withoutAgent: Bool = false) async throws -> FirmwareUpdateResult {
        let machine = try await world.library.machine(named: "win")
        let running = runsWindows(machine)
        defer { running.cancel() }
        return try await world.supervisor.updateFirmware(named: "win", withoutAgent: withoutAgent, job: JobID())
    }

    func failure(withoutAgent: Bool = false) async -> FirmwareUpdateProblem? {
        do {
            _ = try await update(withoutAgent: withoutAgent)
            return nil
        } catch ServiceError.firmwareUpdate(_, let problem) {
            return problem
        } catch {
            Issue.record("\(error)")
            return nil
        }
    }

    func events() async throws -> [VirtualMachineEvent.Kind] {
        try await world.supervisor.events(after: nil, of: "win", waiting: .zero).map(\.kind)
    }

    func state() async throws -> VirtualMachineState {
        try await world.supervisor.info(of: "win").status.state
    }

    @Test func swapsTheFirmwareBetweenASuspendAndAResume() async throws {
        let machine = try await windows()

        let result = try await update()

        let snapshot = try #require(try await world.library.snapshots(of: machine).first)
        #expect(snapshot.name == "Before firmware \(Self.newBuild)")
        #expect(snapshot.origin == .beforeFirmwareUpdate(from: "2025.02-8+deb13u1", to: Self.newBuild))
        #expect(snapshot.firmware == machine.firmware, "the snapshot keeps the build it holds")
        #expect(await world.store.snapshotFirmware[snapshot.id] == Self.old)
        #expect(world.launcher.launched == [machine.id, machine.id], "two boots, each after the snapshot")
        #expect(guest.bitLockerRequests == [.suspend(reboots: 1), .status, .resume])
        #expect(await world.store.firmwareReplacements.map(\.code) == [Self.newCode])
        #expect(await world.store.firmware(of: machine.id) == Self.new)
        let to = FirmwareRecord(version: Self.newBuild, sha256: Self.new.sha256)
        #expect(try await world.library.machine(named: "win").firmware == to)
        #expect(
            result
                == FirmwareUpdateResult(
                    machine: "win", from: machine.firmware, to: to, updated: true,
                    snapshot: SnapshotReference(snapshot),
                    bitLocker: .suspendedAndResumed))
        #expect(guest.bitLockerVolume.isProtectedByTPM)
        #expect(try await state().isFinal, "the machine ends stopped")
        let events = try await events()
        let job = try #require(
            events.compactMap { if case .firmwareUpdateStarted(let job) = $0 { job } else { nil } }.first)
        #expect(try await world.supervisor.info(of: "win").firmwareUpdate == nil)
        #expect(
            events.contains(
                .firmwareUpdated(from: "2025.02-8+deb13u1", to: Self.newBuild, bitLocker: .suspendedAndResumed)))
        #expect(events.last == .firmwareUpdateEnded, "\(job)")
    }

    @Test func theSameBuildChangesNothing() async throws {
        let machine = try await windows { $0.firmware = nil }
        await world.store.setFirmwareFile(Self.old, at: Self.newCode)

        let result = try await update()

        #expect(!result.updated && result.to.sha256 == Self.old.sha256)
        #expect(try await world.library.snapshots(of: machine).isEmpty)
        #expect(world.launcher.launched.isEmpty && guest.bitLockerRequests.isEmpty)
        #expect(await world.store.firmwareReplacements.isEmpty)
        #expect(
            try await world.library.machine(named: "win").firmware?.version == Self.newBuild, "the record is the file's"
        )
    }

    @Test func refusesWhatItDoesNotUpdate() async throws {
        let machine = try await windows()
        _ = try await world.run(machine)
        #expect(await failure() == .running)
        let refused = ServiceError.firmwareUpdate(machine: "win", .running).explanation
        #expect(refused.actions == [.shutDown(machine: "win")])

        var linux = try await world.createMachine("dev")
        linux = try await world.library.machine(named: linux.name)
        await #expect(throws: ServiceError.firmwareUpdate(machine: "dev", .notWindowsOnTheEngine)) {
            try await world.supervisor.updateFirmware(named: "dev", withoutAgent: false, job: JobID())
        }
    }

    @Test func refusesASuspendedMachine() async throws {
        let machine = try await windows()
        await world.store.suspend(machine.id, UpdateWorld.suspension)

        await #expect(throws: ServiceError.machineSuspended("win")) {
            try await world.supervisor.updateFirmware(named: "win", withoutAgent: false, job: JobID())
        }
        #expect(await world.store.firmwareReplacements.isEmpty)
    }

    @Test func aNewBuildLaidOutOtherwiseIsRefused() async throws {
        let machine = try await windows()
        var other = FakeMachineStore.defaultVariableStore
        other.storeSize = 0x3C000
        await world.store.setVariableStore(
            other, at: FakeImageProvider.firmware(.edk2SecureBoot, version: Self.newBuild).variables)

        guard case .storeLayout(let difference)? = await failure() else {
            Issue.record("not refused for its layout")
            return
        }
        #expect(difference.contains("variable store"))
        #expect(try await world.library.snapshots(of: machine).isEmpty && world.launcher.launched.isEmpty)
    }

    @Test func aSilentAgentChangesNothing() async throws {
        let machine = try await windows()
        boots.withLock { $0 = [[.noAgent(updateWorkShown: false)]] }

        #expect(await failure() == .agentSilent(minutes: 10))

        let explanation = ServiceError.firmwareUpdate(machine: "win", .agentSilent(minutes: 10)).explanation
        #expect(
            explanation.actions == [
                .updateFirmwareWithoutAgent(machine: "win"),
                .start(machine: "win", withoutNetwork: false, queue: false),
            ])
        #expect(await world.store.firmwareReplacements.isEmpty && guest.bitLockerRequests.isEmpty)
        #expect(try await world.library.snapshots(of: machine).count == 1, "the snapshot stays")
        #expect(try await state().isFinal)
    }

    @Test func updateWorkOnTheScreenSaysTheLongestWait() async throws {
        _ = try await windows()
        boots.withLock { $0 = [[.noAgent(updateWorkShown: true)]] }

        #expect(await failure() == .agentSilent(minutes: 30))
        #expect(await world.store.firmwareReplacements.isEmpty)
    }

    @Test func aStopCodeBeforeTheAgentNamesIt() async throws {
        _ = try await windows()
        let code = WindowsStopCode(name: "CRITICAL_PROCESS_DIED", code: 0xEF)
        boots.withLock { $0 = [[.stopCode(code)]] }

        #expect(await failure() == .stopCode(code))

        let explanation = ServiceError.firmwareUpdate(machine: "win", .stopCode(code)).explanation
        #expect(explanation.problem.description.contains("Stop code: CRITICAL_PROCESS_DIED (0xEF)"))
        #expect(explanation.actions.map(\.kind) == [.start, .updateFirmwareWithoutAgent])
        #expect(await world.store.firmwareReplacements.isEmpty && guest.bitLockerRequests.isEmpty)
        #expect(try await state().isFinal)
    }

    @Test func bitLockersScreenBeforeTheAgentTurnsTheMachineOff() async throws {
        _ = try await windows()
        boots.withLock { $0 = [[.bitLockerScreen]] }

        #expect(await failure() == .preBootScreen)

        let actions = ServiceError.firmwareUpdate(machine: "win", .preBootScreen).explanation.actions
        #expect(actions.map(\.kind) == [.start, .updateFirmwareWithoutAgent])
        #expect(await world.store.firmwareReplacements.isEmpty)
        #expect(try await state().isFinal)
    }

    @Test func windowsRefusingTheSuspensionChangesNothing() async throws {
        _ = try await windows()
        guest.failBitLocker(
            .suspend,
            with: .guestRequestFailed("Win32_EncryptableVolume.DisableKeyProtectors returned 0x80310030"))

        #expect(
            await failure() == .notSuspended("Win32_EncryptableVolume.DisableKeyProtectors returned 0x80310030"))
        #expect(await world.store.firmwareReplacements.isEmpty)
        #expect(world.launcher.launched.count == 1)
        let actions = ServiceError.firmwareUpdate(machine: "win", .notSuspended("")).explanation.actions
        #expect(actions.map(\.kind) == [.start, .updateFirmwareWithoutAgent])
    }

    // Without a status after the suspension nothing confirms it held, so the job resumes it and swaps nothing.
    @Test func aStatusThatCannotBeReadAfterTheSuspensionChangesNothing() async throws {
        _ = try await windows()
        guest.failBitLocker(.status, with: .guestRequestFailed("Win32_EncryptableVolume.GetSuspendCount failed"))

        #expect(await failure() == .notSuspended("Win32_EncryptableVolume.GetSuspendCount failed"))
        #expect(guest.bitLockerRequests == [.suspend(reboots: 1), .status, .resume])
        #expect(guest.bitLockerVolume.isProtectedByTPM)
        #expect(await world.store.firmwareReplacements.isEmpty && world.launcher.launched.count == 1)
        #expect(try await state().isFinal)
    }

    // A restart in Windows used the suspension's start on the old firmware: Windows suspends it again.
    @Test func aRestartAfterTheSuspensionSuspendsAgain() async throws {
        _ = try await windows()
        guest.restartAfterTheNextSuspension()

        let result = try await update()

        #expect(result.bitLocker == .suspendedAndResumed)
        #expect(guest.bitLockerRequests == [.suspend(reboots: 1), .status, .suspend(reboots: 1), .resume])
    }

    @Test func aSecondSuspensionWindowsRefusesChangesNothing() async throws {
        _ = try await windows()
        guest.restartAfterTheNextSuspension(
            thenFailingSuspensionsWith: .guestRequestFailed("DisableKeyProtectors returned 0x80310030"))

        #expect(await failure() == .notSuspended("DisableKeyProtectors returned 0x80310030"))
        #expect(guest.bitLockerRequests == [.suspend(reboots: 1), .status, .suspend(reboots: 1), .resume])
        #expect(await world.store.firmwareReplacements.isEmpty && world.launcher.launched.count == 1)
    }

    @Test func aDriveWithoutATPMProtectorStillBootsTheNewFirmware() async throws {
        _ = try await windows()
        guest.bitLockerVolume = BitLockerStatus(present: true, conversion: 1, protection: 1, tpmProtector: false)

        let result = try await update()

        #expect(result.bitLocker == .notNeeded(.noTPMProtector))
        #expect(guest.bitLockerRequests == [.suspend(reboots: 1)], "nothing to resume")
        #expect(world.launcher.launched.count == 2)
    }

    // Windows counts each start down; the job's first start uses one of the person's three.
    @Test func leavesASuspensionThePersonMadeAsItWas() async throws {
        _ = try await windows()
        guest.bitLockerVolume = BitLockerStatus(
            present: true, conversion: 1, protection: 0, tpmProtector: true, suspendCount: 3)

        let result = try await update()

        #expect(result.bitLocker == .alreadySuspended(reboots: 2))
        #expect(!guest.bitLockerRequests.contains(.resume))
    }

    @Test func withoutTheAgentOnlySavesAndSwaps() async throws {
        let machine = try await windows()

        let result = try await update(withoutAgent: true)

        #expect(result.bitLocker == .notAsked && result.updated)
        #expect(world.launcher.launched.isEmpty && guest.bitLockerRequests.isEmpty)
        #expect(try await world.library.snapshots(of: machine).count == 1)
        #expect(await world.store.firmware(of: machine.id) == Self.new)
        #expect(
            try await events().contains(
                .firmwareUpdated(from: "2025.02-8+deb13u1", to: Self.newBuild, bitLocker: .notAsked)))
    }

    @Test func aRecoveryScreenOnTheNewFirmwareNamesTheSnapshotToRevertTo() async throws {
        let machine = try await windows()
        boots.withLock { $0 = [[], [.bitLockerScreen]] }

        let problem = try #require(await failure())

        let snapshot = SnapshotReference(try #require(try await world.library.snapshots(of: machine).first))
        #expect(problem == .didNotBoot(snapshot: snapshot, bitLockerScreen: true))
        let actions = ServiceError.firmwareUpdate(machine: "win", problem).explanation.actions
        #expect(
            actions == [
                .revert(machine: "win", snapshot: snapshot),
                .start(machine: "win", withoutNetwork: false, queue: false),
            ])
        #expect(
            try await events().contains(
                .firmwareUpdated(from: "2025.02-8+deb13u1", to: Self.newBuild, bitLocker: .notResumed)))
        #expect(try await state().isFinal)

        // The snapshot puts the old firmware and its record back.
        _ = try await world.supervisor.revert("win", to: snapshot.id.uuidString)
        #expect(await world.store.firmware(of: machine.id) == Self.old)
        #expect(try await world.library.machine(named: "win").firmware == machine.firmware)
    }

    @Test func aResumeWindowsRefusesSaysTheKeyStaysUnprotected() async throws {
        _ = try await windows()
        guest.failBitLocker(.resume, with: .guestRequestFailed("EnableKeyProtectors returned 0x80310042"))

        #expect(await failure() == .notResumed("EnableKeyProtectors returned 0x80310042"))
        #expect(
            try await events().contains(
                .firmwareUpdated(from: "2025.02-8+deb13u1", to: Self.newBuild, bitLocker: .notResumed)))
    }

    @Test func aSwapThatFailsBootsTheOldFirmwareToResume() async throws {
        let machine = try await windows()
        let swap = ServiceError.storageFailed("the clone of firmware.fd failed")
        await world.store.setReplaceFirmwareFailure(swap)

        let problem = try #require(await failure())

        let snapshot = SnapshotReference(try #require(try await world.library.snapshots(of: machine).first))
        #expect(
            problem
                == .notFinished(
                    snapshot: snapshot, updated: false, suspended: false,
                    reason: ServiceError.text(of: swap).description))
        #expect(ServiceError.firmwareUpdate(machine: "win", problem).explanation.actions.isEmpty)
        #expect(guest.bitLockerRequests.last == .resume)
        #expect(world.launcher.launched.count == 2)
        #expect(try await world.library.machine(named: "win").firmware == machine.firmware)
        #expect(!(try await events()).contains { if case .firmwareUpdated = $0 { true } else { false } })
    }

    // A start refused after the swap leaves the machine stopped and says what is left: the new firmware, BitLocker
    // suspended until Windows starts, and the snapshot.
    @Test func aStartRefusedAfterTheSwapSaysWhatIsLeft() async throws {
        let machine = try await windows()
        launchFailureAfterAStop.withLock { $0 = .storageFailed("no worker") }

        let problem = try #require(await failure())

        let snapshot = SnapshotReference(try #require(try await world.library.snapshots(of: machine).first))
        guard case .notFinished(let held, true, true, let reason) = problem else {
            Issue.record("\(problem)")
            return
        }
        #expect(held == snapshot && reason.contains("no worker"), "\(reason)")
        let explanation = ServiceError.firmwareUpdate(machine: "win", problem).explanation
        #expect(
            explanation.actions == [
                .start(machine: "win", withoutNetwork: false, queue: false),
                .revert(machine: "win", snapshot: snapshot),
            ])
        #expect(explanation.problem.description.contains("may stay unprotected"))
        #expect(await world.store.firmware(of: machine.id) == Self.new)
        #expect(try await world.library.machine(named: "win").firmware?.sha256 == Self.new.sha256)
        #expect(guest.bitLockerRequests == [.suspend(reboots: 1), .status])
        #expect(
            try await events().contains(
                .firmwareUpdated(from: "2025.02-8+deb13u1", to: Self.newBuild, bitLocker: .notResumed)))
        #expect(try await state().isFinal)
    }

    @Test func anUnrecordedBuildIsNoFrom() async throws {
        let machine = try await windows {
            $0.firmware = FirmwareRecord(version: "0.9", sha256: String(repeating: "c", count: 64))
        }

        let result = try await update()

        #expect(result.from == nil)
        let snapshot = try #require(try await world.library.snapshots(of: machine).first)
        #expect(snapshot.origin == .beforeFirmwareUpdate(from: nil, to: Self.newBuild))
        #expect(snapshot.firmware == nil, "config.json's record is not the build firmware.fd is")
    }

    // Marked from its checks to its end: a start, another update and a revert wait for it or are refused.
    @Test func refusesAStartAndAnotherUpdateMeanwhile() async throws {
        _ = try await windows()
        await world.store.holdStaging()
        let supervisor = world.supervisor
        let job = JobID()
        let updating = Task { try await supervisor.updateFirmware(named: "win", withoutAgent: true, job: job) }
        try await eventually(timeout: .seconds(20)) { await world.store.heldStagingCount == 1 }

        await #expect(throws: ServiceError.firmwareUpdate(machine: "win", .updating(job: job))) {
            _ = try await supervisor.startMachine(named: "win", options: StartOptions())
        }
        await #expect(throws: ServiceError.firmwareUpdate(machine: "win", .updating(job: job))) {
            try await supervisor.updateFirmware(named: "win", withoutAgent: true, job: JobID())
        }
        let info = try await supervisor.info(of: "win")
        #expect(info.firmwareUpdate == job)

        await world.store.releaseStaging()
        _ = try await updating.value
        #expect(try await supervisor.info(of: "win").firmwareUpdate == nil)
    }

    @Test func infoNamesTheBuildANewMachineGets() async throws {
        _ = try await windows()
        await world.images.setFirmwareVersion(Self.newBuild, cached: Self.newBuild)

        let info = try await world.supervisor.info(of: "win")

        #expect(info.firmwareOffered == Self.newBuild)
        #expect(info.configuration?.firmware?.version == "2025.02-8+deb13u1")
    }
}
