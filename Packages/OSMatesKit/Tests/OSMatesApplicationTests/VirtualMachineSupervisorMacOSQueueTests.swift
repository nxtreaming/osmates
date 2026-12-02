import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0104: osmatesd counts its macOS machines that hold one of Virtualization.framework's two places. A third is
// refused once its own refusals pass and before anything is saved or launched, or waits in line, first in, first out,
// and runs its whole start at its turn.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorMacOSQueueTests {
    let world = UpdateWorld()

    // A machine that last ran on this build saves nothing first; one of build B is saved before its start (ADR-0094).
    @discardableResult
    func macOS(_ name: String, lastRan: AppBuild? = FakeInstalledApp.a, network: NetworkSpec? = nil) async throws
        -> MachineConfiguration
    {
        let address = MACAddress.randomLocallyAdministered()
        var machine = MachineConfiguration(
            name: name, operatingSystem: .macOS, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
            network: network.map { .vmnet(network: $0, ownership: .daemon, macAddress: address) }
                ?? .nat(macAddress: address),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2), account: GuestAccount(user: "ana"))
        machine.lastBuild = lastRan
        try await world.store.update(machine)
        return machine
    }

    func twoRunning() async throws -> (MachineConfiguration, MachineConfiguration) {
        let (mac1, mac2) = (try await macOS("mac1"), try await macOS("mac2"))
        _ = try await world.run(mac1, worker: 7)
        _ = try await world.run(mac2, worker: 8)
        return (mac1, mac2)
    }

    func start(_ name: String, queue: Bool = false) async throws -> VirtualMachineStatus {
        try await world.supervisor.startMachine(named: name, options: StartOptions(queue: queue))
    }

    func status(_ name: String) async throws -> VirtualMachineStatus {
        try await world.supervisor.info(of: name).status
    }

    func launches(of machine: MachineConfiguration) -> Int {
        world.launcher.launched.filter { $0 == machine.id }.count
    }

    func savedFirst(_ machine: MachineConfiguration) async throws -> Int {
        try await world.library.snapshots(of: machine).filter { $0.origin.kind == .beforeUpdate }.count
    }

    @Test func aThirdIsRefusedBeforeAnythingIsSavedOrLaunched() async throws {
        _ = try await twoRunning()
        let mac3 = try await macOS("mac3", lastRan: FakeInstalledApp.b)

        await #expect(
            throws: ServiceError.macOSMachineLimit(
                machine: "mac3", running: ["mac1", "mac2"], othersHoldSlots: false, canWait: true)
        ) { try await start("mac3") }

        #expect(launches(of: mac3) == 0)
        #expect(try await savedFirst(mac3) == 0, "the snapshot of a first start on another version waits too")
        let explanation = ServiceError.macOSMachineLimit(
            machine: "mac3", running: ["mac1", "mac2"], othersHoldSlots: false, canWait: true
        ).explanation
        #expect(explanation.kind == .temporary)
        #expect(explanation.actions == [.start(machine: "mac3", withoutNetwork: false, queue: true)])
    }

    @Test func aLinuxMachineStartsMeanwhile() async throws {
        _ = try await twoRunning()
        let dev = try await world.createMachine("dev")

        #expect(try await start("dev").state == .starting)
        #expect(launches(of: dev) == 1)
    }

    @Test func aQueuedStartWaitsWithItsPlaceAndASecondStartJoinsIt() async throws {
        _ = try await twoRunning()
        let mac3 = try await macOS("mac3")
        let mac4 = try await macOS("mac4")

        let first = try await start("mac3", queue: true)
        let second = try await start("mac4", queue: true)
        let again = try await start("mac3")

        #expect(first.state == .starting && first.startWait?.place == 1)
        #expect(first.startWait?.running == ["mac1", "mac2"])
        #expect(second.startWait?.place == 2)
        #expect(again.startWait?.place == 1, "a start of a waiting machine returns its wait")
        #expect(launches(of: mac3) == 0 && launches(of: mac4) == 0)
        #expect(try await status("mac4").detail?.hasSuffix("second in line") == true)
    }

    // The head runs its whole start again, its first start's snapshot among it (ADR-0094).
    @Test func aStopHandsThePlaceToTheFirstInLineOnly() async throws {
        let (mac1, _) = try await twoRunning()
        let mac3 = try await macOS("mac3", lastRan: FakeInstalledApp.b)
        let mac4 = try await macOS("mac4")
        _ = try await start("mac3", queue: true)
        _ = try await start("mac4", queue: true)

        try await world.supervisor.report(.stopped, detail: nil, for: mac1.id)

        try await eventually(timeout: .seconds(20)) { launches(of: mac3) == 1 }
        #expect(launches(of: mac4) == 0)
        #expect(try await status("mac4").startWait?.place == 1)
        #expect(try await savedFirst(mac3) == 1)
        #expect(try await status("mac3").startWait == nil)
    }

    @Test func aHandOnWhoseRoomCheckFailsFailsThatStart() async throws {
        let (mac1, _) = try await twoRunning()
        let mac3 = try await macOS("mac3")
        _ = try await start("mac3", queue: true)
        await world.store.setVolume(LibraryVolume(name: "Macintosh HD", available: 1 << 30, free: 1 << 30))

        try await world.supervisor.report(.stopped, detail: nil, for: mac1.id)

        try await eventually(timeout: .seconds(20)) { try await status("mac3").state == .failed }
        #expect(try await status("mac3").failure?.code == "insufficientSpace")
        #expect(launches(of: mac3) == 0)
    }

    @Test func aRefusalAtItsTurnFailsThatStartAndTheNextIsTried() async throws {
        let (mac1, _) = try await twoRunning()
        var mac3 = try await macOS("mac3")
        let mac4 = try await macOS("mac4")
        _ = try await start("mac3", queue: true)
        _ = try await start("mac4", queue: true)
        mac3.memorySize = 1 << 50
        try await world.store.update(mac3)

        try await world.supervisor.report(.stopped, detail: nil, for: mac1.id)

        try await eventually(timeout: .seconds(20)) { launches(of: mac4) == 1 }
        #expect(try await status("mac3").state == .failed)
        #expect(try await status("mac3").failure?.code == "settingOutOfRange")
        #expect(launches(of: mac3) == 0)
    }

    // A Virtualization.framework start that fails while it starts ends with its worker, which holds its place until
    // it is gone (ADR-0078).
    @Test func anEndingWorkerHoldsItsPlaceUntilItExits() async throws {
        let mac1 = try await macOS("mac1")
        let mac2 = try await macOS("mac2")
        let mac3 = try await macOS("mac3")
        _ = try await world.run(mac1, worker: 7)
        _ = try await start("mac2")
        _ = try await world.supervisor.checkIn(mac2.id, worker: 8, control: FakeMachineControl())
        try await world.supervisor.report(
            WorkerReport(.failed, detail: "not started", worker: 8, endsWorker: true), for: mac2.id)

        #expect(try await start("mac3", queue: true).startWait?.running == ["mac1", "mac2"])
        world.launcher.exit(8)

        try await eventually(timeout: .seconds(20)) { launches(of: mac3) == 1 }
    }

    @Test func aStopADeleteOrACancelEndsAWaitWithoutALaunch() async throws {
        let (mac1, _) = try await twoRunning()
        let mac3 = try await macOS("mac3")
        let mac4 = try await macOS("mac4")
        let mac5 = try await macOS("mac5")
        _ = try await start("mac3", queue: true)
        _ = try await start("mac4", queue: true)

        try await world.supervisor.stop(mac3.id)
        try await world.supervisor.deleteMachine(named: "mac4")
        let job = try await world.jobs.startJob(
            .startMachine(name: "mac5", readiness: .running, options: StartOptions(queue: true)))
        try await eventually(timeout: .seconds(20)) {
            let progress = try await world.jobs.job(job.id, waiting: .zero).progress
            return progress?.message.description.hasPrefix("Waiting for mac1") == true
        }
        try await world.jobs.cancelJob(job.id)
        try await eventually(timeout: .seconds(20)) { try await status("mac5").state == .stopped }
        try await world.supervisor.report(.stopped, detail: nil, for: mac1.id)
        try await Task.sleep(for: .milliseconds(200))

        #expect(try await status("mac3").state == .stopped)
        #expect(try await world.library.machines().contains { $0.id == mac4.id } == false)
        #expect(launches(of: mac3) == 0 && launches(of: mac5) == 0)
        let states = try await world.supervisor.events(after: nil, of: "mac3", waiting: .zero).compactMap { event in
            if case .state(let state, _) = event.kind { state } else { nil }
        }
        #expect(states == [.starting, .stopped])
    }

    // A stopped machine's window let go of its machine (ADR-0048); a suspended machine has no worker.
    @Test func aSuspendedOrStoppedMachineWhoseWorkerStaysHoldsNoPlace() async throws {
        let (mac1, mac2) = try await twoRunning()
        let mac3 = try await macOS("mac3")
        try await world.supervisor.report(WorkerReport(.suspended, worker: 7), for: mac1.id)
        try await world.supervisor.report(.stopped, detail: nil, for: mac2.id)

        #expect(try await start("mac3").state == .starting)
        #expect(launches(of: mac3) == 1)
    }

    @Test func aMachineFromASpecFileIsRefusedAndCannotWait() async throws {
        _ = try await twoRunning()
        var spec = Fixtures.spec()
        spec.boot = .macOS(
            MacOSBoot(hardwareModel: URL(filePath: "/tmp/hw"), auxiliaryStorage: URL(filePath: "/tmp/aux")))

        await #expect(
            throws: ServiceError.macOSMachineLimit(
                machine: spec.name, running: ["mac1", "mac2"], othersHoldSlots: false, canWait: false)
        ) { try await world.supervisor.start(spec) }
        #expect(world.launcher.launched.filter { $0 == spec.id }.isEmpty)
    }

    // The head the framework refused waits at the front again while one of osmatesd's machines holds a place; with
    // none, another app holds them, and nothing is waited for. Each refused run lets go of its network (ADR-0148).
    @Test func theFrameworksRefusalPutsTheHeadBackOrSaysAnotherAppHoldsThePlaces() async throws {
        let (mac1, mac2) = try await twoRunning()
        let lab = NetworkSpec(name: "lab", mode: .hostOnly)
        let mac3 = try await macOS("mac3", network: lab)
        _ = try await macOS("mac4")
        _ = try await start("mac3", queue: true)
        _ = try await start("mac4", queue: true)
        try await world.supervisor.report(.stopped, detail: nil, for: mac1.id)
        try await eventually(timeout: .seconds(20)) { launches(of: mac3) == 1 }
        _ = try await world.supervisor.checkIn(mac3.id, worker: 9, control: FakeMachineControl())
        #expect(world.networks.held.count == 1)

        try await world.supervisor.report(
            WorkerReport(.failed, detail: "refused", startFailure: .machineLimit, worker: 9), for: mac3.id)

        #expect(try await status("mac3").startWait?.place == 1)
        #expect(try await status("mac4").startWait?.place == 2)
        #expect(launches(of: mac3) == 1, "it waits for mac2 to stop, not at once")
        try await eventually(timeout: .seconds(20)) { world.networks.held.isEmpty }
        #expect(await world.networks.networks().isEmpty)
        try await world.supervisor.deleteMachine(named: "mac4")
        try await world.supervisor.report(.stopped, detail: nil, for: mac2.id)
        try await eventually(timeout: .seconds(20)) { launches(of: mac3) == 2 }
        _ = try await world.supervisor.checkIn(mac3.id, worker: 10, control: FakeMachineControl())
        #expect(world.networks.held.count == 1, "the start at its turn leases lab again")
        try await world.supervisor.report(
            WorkerReport(.failed, detail: "refused", startFailure: .machineLimit, worker: 10), for: mac3.id)

        let failed = try await status("mac3")
        #expect(failed.state == .failed && failed.startWait == nil)
        #expect(failed.failure?.code == "macOSMachineLimit")
        #expect(
            failed.failure?.problem.description.contains("another app, or OSMates in another user's session") == true)
        #expect(failed.failure?.actions.isEmpty == true)
        try await eventually(timeout: .seconds(20)) { world.networks.held.isEmpty }
        #expect(world.networks.acquired == [lab, lab])
    }

    // Cancel Start of a refused start leaves no network running nor its name held, and the next start leases it anew.
    @Test func aRefusedStartThatIsCancelledHoldsNoNetwork() async throws {
        let (mac1, _) = try await twoRunning()
        let mac3 = try await macOS("mac3", network: NetworkSpec(name: "lab", mode: .hostOnly))
        _ = try await start("mac3", queue: true)
        try await world.supervisor.report(.stopped, detail: nil, for: mac1.id)
        try await eventually(timeout: .seconds(20)) { launches(of: mac3) == 1 }
        _ = try await world.supervisor.checkIn(mac3.id, worker: 9, control: FakeMachineControl())
        try await world.supervisor.report(
            WorkerReport(.failed, detail: "refused", startFailure: .machineLimit, worker: 9), for: mac3.id)
        world.launcher.exit(9)

        await world.supervisor.cancelStartWait(of: mac3.id)

        #expect(try await status("mac3").state == .stopped)
        try await eventually(timeout: .seconds(20)) { world.networks.held.isEmpty }
        #expect(await world.networks.networks().isEmpty)
        _ = try await world.run(mac3, worker: 11)
        #expect(world.networks.held.count == 1)
        try await world.supervisor.report(.stopped, detail: nil, for: mac3.id)
        try await eventually(timeout: .seconds(20)) { world.networks.held.isEmpty }
        #expect(world.networks.acquired.count == 2)
    }

    @Test func anUpdatesDrainEndsTheLineAndNothingWaitingHoldsIt() async throws {
        _ = try await twoRunning()
        let mac3 = try await macOS("mac3")
        let job = try await world.jobs.startJob(
            .startMachine(name: "mac3", readiness: .running, options: StartOptions(queue: true)))
        try await eventually(timeout: .seconds(20)) { try await status("mac3").startWait != nil }
        #expect(await world.supervisor.runningNames() == ["mac1", "mac2"])

        world.update()
        _ = try await world.host().drain(
            [:], application: world.app.launchPath.path(percentEncoded: false), caller: FakeInstalledApp.b.signature)

        let ended = try await world.jobs.job(job.id, waiting: .seconds(10))
        #expect(ended.state == .failed)
        #expect(ended.failure?.explanation.code == "updatePending")
        #expect(try await status("mac3").state == .stopped)
        #expect(launches(of: mac3) == 0)
    }

    // A creation of macOS that waits for a place, with its step.
    func waitingCreation() async throws -> JobStatus {
        let job = try await world.jobs.startJob(
            .createMachine(
                MachineRequest(
                    name: "mac9", image: RestoreImage.catalogID, cpuCount: 2, memorySize: 4 << 30,
                    diskSize: 64 << 30, password: "secret-pw")))
        try await eventually(timeout: .seconds(20)) {
            try await world.jobs.job(job.id, waiting: .zero).progress?.step == .waitingForMacOS
        }
        #expect(world.launcher.launched.count == 2)
        return job
    }

    @Test func aMacOSInstallationWaitsForAPlaceAndACancelEndsIt() async throws {
        let (mac1, _) = try await twoRunning()
        let job = try await waitingCreation()

        try await world.jobs.cancelJob(job.id)

        #expect(try await world.jobs.job(job.id, waiting: .seconds(10)).state == .cancelled)
        try await world.supervisor.report(.stopped, detail: nil, for: mac1.id)
        try await Task.sleep(for: .milliseconds(200))
        #expect(world.launcher.launched.count == 2, "the line hands nothing to it")
        #expect(try await world.supervisor.library().creations.isEmpty)
    }

    @Test func aWaitingInstallationLaunchesItsWorkerOnceAPlaceFrees() async throws {
        let (mac1, _) = try await twoRunning()
        let job = try await waitingCreation()

        try await world.supervisor.report(.stopped, detail: nil, for: mac1.id)

        try await eventually(timeout: .seconds(20)) { world.launcher.launched.count == 3 }
        try await eventually(timeout: .seconds(20)) {
            guard case .installingMacOS? = try await world.jobs.job(job.id, waiting: .zero).progress?.step else {
                return false
            }
            return true
        }
        try await world.jobs.cancelJob(job.id)
    }

    // The installation the line handed a place to that the framework refuses ends its worker and waits at the front
    // again: it launches once mac2 lets go, not at once (ADR-0104 point 10).
    @Test func aRefusedInstallationWaitsAgainForOneOfItsOwnToStop() async throws {
        let (mac1, mac2) = try await twoRunning()
        let job = try await waitingCreation()
        try await world.supervisor.report(.stopped, detail: nil, for: mac1.id)
        try await eventually(timeout: .seconds(20)) { world.launcher.launched.count == 3 }
        let id = try #require(world.launcher.launched.last)
        _ = try await world.supervisor.checkIn(id, worker: 9, control: FakeMachineControl())

        try await world.supervisor.report(
            WorkerReport(.failed, detail: "refused", startFailure: .machineLimit, worker: 9), for: id)
        world.launcher.exit(9)

        // The wait after the installation's step: until that step shows, the job may still show the first wait.
        try await eventually(timeout: .seconds(20)) {
            let steps = try await world.jobs.job(job.id, waiting: .zero).creationSteps ?? []
            return steps.suffix(2) == [.installingMacOS(fraction: 0), .waitingForMacOS]
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(world.launcher.launched.count == 3, "it waits for mac2 to stop, not at once")
        let waiting = try await world.jobs.job(job.id, waiting: .zero)
        #expect(waiting.state == .running && waiting.progress?.step == .waitingForMacOS)
        #expect(try await world.supervisor.library().creations.first?.creation.failure == nil)
        try await world.supervisor.report(.stopped, detail: nil, for: mac2.id)
        try await eventually(timeout: .seconds(20)) { world.launcher.launched.count == 4 }
        #expect(world.launcher.launched.last == id)
        try await world.jobs.cancelJob(job.id)
    }

    @Test func anUpdatesDrainInterruptsAWaitingCreation() async throws {
        _ = try await twoRunning()
        let job = try await waitingCreation()

        world.update()
        _ = try await world.host().drain(
            [:], application: world.app.launchPath.path(percentEncoded: false), caller: FakeInstalledApp.b.signature)

        let ended = try await world.jobs.job(job.id, waiting: .seconds(10))
        #expect(ended.state == .failed)
        #expect(ended.failure?.explanation.code == "updatePending")
        let creation = try #require(try await world.supervisor.library().creations.first { $0.name == "mac9" })
        guard case .interrupted(.failed(let explanation)) = creation.state else {
            Issue.record("\(creation.state)")
            return
        }
        // Notices leave it untold by its code (ADR-0110).
        #expect(explanation.code == "updatePending")
        #expect(world.launcher.launched.count == 2)
    }

    // ADR-0093 point 14: a worker of another build that runs a macOS machine holds a place too.
    @Test func aMacOSMachineInAWorkerOfAnotherBuildHoldsAPlace() async throws {
        let mac1 = try await macOS("mac1")
        world.bundleLock.setHolder(
            WorkerLock(pid: 900, build: "0.1.0 (cccc3333)", machine: mac1.id, name: "mac1"),
            at: world.library.machineLock(of: mac1.id))
        await world.supervisor.announce(HostUpdateTests.foreign(mac1), control: FakeForeignControl())
        _ = try await world.run(try await macOS("mac2"), worker: 8)
        _ = try await macOS("mac3")

        await #expect(
            throws: ServiceError.macOSMachineLimit(
                machine: "mac3", running: ["mac1", "mac2"], othersHoldSlots: false, canWait: true)
        ) { try await start("mac3") }
    }

    // A revert of a stopped machine to memory boots it, which cannot wait (ADR-0104 point 8).
    @Test func aRevertOfAStoppedMacOSMachineToMemoryIsRefusedWhileTwoRun() async throws {
        _ = try await twoRunning()
        let mac3 = try await macOS("mac3")
        await world.store.suspend(mac3.id, UpdateWorld.suspension)
        _ = try await world.supervisor.createSnapshot(of: "mac3", named: "warm", includingMemory: true)

        await #expect(
            throws: ServiceError.macOSMachineLimit(
                machine: "mac3", running: ["mac1", "mac2"], othersHoldSlots: false, canWait: false)
        ) { _ = try await world.supervisor.revert("mac3", to: "warm") }
        #expect(launches(of: mac3) == 0)
    }

    // Memory that did not load leaves the machine to boot from its disk in the place its restore had.
    @Test func aBootFromTheDiskAfterARestoreThatFailedKeepsItsPlace() async throws {
        let mac1 = try await macOS("mac1")
        _ = try await world.run(mac1, worker: 7)
        let mac2 = try await macOS("mac2")
        await world.store.suspend(mac2.id, UpdateWorld.suspension)
        _ = try await world.supervisor.createSnapshot(of: "mac2", named: "warm", includingMemory: true)
        _ = try await world.supervisor.revert("mac2", to: "warm")
        _ = try await world.supervisor.checkIn(mac2.id, worker: 8, control: FakeMachineControl())
        let mac3 = try await macOS("mac3")
        #expect(try await start("mac3", queue: true).startWait?.running == ["mac1", "mac2"])

        try await world.supervisor.report(
            .stopped, detail: "The saved memory did not load: it differs", restoreFailure: "it differs", for: mac2.id)

        try await eventually(timeout: .seconds(20)) { launches(of: mac2) == 2 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(launches(of: mac3) == 0)
        #expect(try await status("mac3").startWait?.place == 1)
    }

    // A stop that discards memory still discards it once it has ended the machine's wait (ADR-0064).
    @Test func aStopThatDiscardsMemoryEndsTheWaitAndDiscardsIt() async throws {
        _ = try await twoRunning()
        let mac3 = try await macOS("mac3")
        await world.store.suspend(mac3.id, UpdateWorld.suspension)
        #expect(try await start("mac3", queue: true).startWait?.place == 1)

        _ = try await world.supervisor.stop(mac3.id, force: false, workspace: .take, discardingMemory: true)

        #expect(await world.store.suspensions[mac3.id] == nil)
        #expect(try await status("mac3").startWait == nil)
        let mac4 = try await macOS("mac4")
        _ = try await start("mac4", queue: true)
        _ = try await world.supervisor.stop(mac4.id, force: false, workspace: .take, discardingMemory: true)
        #expect(try await status("mac4").state == .stopped, "one with no memory only leaves the line")
    }

    // Those in line take the places that free first, though only one machine runs while the head waits again.
    @Test func aNewStartQueuesBehindThoseInLine() async throws {
        let (mac1, _) = try await twoRunning()
        let mac3 = try await macOS("mac3")
        let mac4 = try await macOS("mac4")
        _ = try await start("mac3", queue: true)
        try await world.supervisor.report(.stopped, detail: nil, for: mac1.id)
        try await eventually(timeout: .seconds(20)) { launches(of: mac3) == 1 }
        _ = try await world.supervisor.checkIn(mac3.id, worker: 9, control: FakeMachineControl())
        try await world.supervisor.report(
            WorkerReport(.failed, detail: "refused", startFailure: .machineLimit, worker: 9), for: mac3.id)
        #expect(try await status("mac3").startWait?.place == 1)

        await #expect(
            throws: ServiceError.macOSMachineLimit(
                machine: "mac4", running: ["mac2", "mac3"], othersHoldSlots: false, canWait: true)
        ) { try await start("mac4") }
        #expect(try await start("mac4", queue: true).startWait?.place == 2)
        #expect(launches(of: mac4) == 0)
    }

    // ADR-0104 point 11: Virtualization.framework's VZErrorOutOfDiskSpace at a start names the volume to free.
    @Test func aStartThatFillsItsVolumeSaysSo() async throws {
        let mac1 = try await macOS("mac1")
        _ = try await start("mac1")
        _ = try await world.supervisor.checkIn(mac1.id, worker: 7, control: FakeMachineControl())

        try await world.supervisor.report(
            WorkerReport(.failed, detail: "full", startFailure: .noRoom(volume: "Data", available: nil), worker: 7),
            for: mac1.id)

        let failure = try #require(try await status("mac1").failure)
        #expect(failure.code == "volumeFilled")
        #expect(failure.problem == "Data filled up while the machine started.")
        #expect(failure.actions.isEmpty, "a start has no creation to resume")
    }
}

// A revert of a running macOS machine keeps its place, so a start that waits does not take it mid-way (ADR-0104).
extension VirtualMachineSupervisorTests {
    @Test func aRevertOfARunningMacOSMachineRelaunchesItAlthoughAStartWaits() async throws {
        let supervisor = makeSupervisor()
        var machines: [MachineConfiguration] = []
        for name in ["mac1", "mac2", "mac3"] {
            let machine = MachineConfiguration(
                name: name, operatingSystem: .macOS, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
                network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
                display: DisplaySpec(width: 1280, height: 800), account: GuestAccount(user: "ana"))
            try await store.update(machine)
            machines.append(machine)
        }
        _ = try await runMachine(machines[0], in: supervisor)
        _ = try await supervisor.startMachine(named: "mac2", options: StartOptions())
        _ = try await supervisor.checkIn(machines[1].id, worker: 8, control: FakeMachineControl())
        try await supervisor.report(WorkerReport(.running, worker: 8), for: machines[1].id)
        _ = try await supervisor.createSnapshot(of: "mac1", named: "clean", includingMemory: false)
        let waiting = try await supervisor.startMachine(named: "mac3", options: StartOptions(queue: true))
        #expect(waiting.startWait?.place == 1)

        let result = try await reverting(supervisor, "mac1", to: "clean")

        #expect(result.status.state == .starting)
        #expect(launcher.launched.filter { $0 == machines[0].id }.count == 2)
        #expect(launcher.launched.filter { $0 == machines[2].id }.isEmpty)
        #expect(try await supervisor.info(of: "mac3").status.startWait?.place == 1)
    }
}
