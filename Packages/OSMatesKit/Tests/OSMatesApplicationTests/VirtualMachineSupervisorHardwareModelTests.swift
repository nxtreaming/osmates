import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// ADR-0132: osmatesd asks Virtualization.framework whether this Mac runs a macOS machine's hardware model. At a start,
// after the already-running refusal and before the hold of another build, the update gate, the room check, the
// suspension's plan, the snapshot of ADR-0094, a place and the line; at a revert that boots it, after the hold refusal
// and before the update gate, a place and the save. This osmatesd runs on macOS 27.0.1 (26A434).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorHardwareModelTests {
    let world = UpdateWorld()

    @discardableResult
    func macOS(_ name: String, installedOn: String? = nil, lastRan: AppBuild? = FakeInstalledApp.a) async throws
        -> MachineConfiguration
    {
        var machine = MachineConfiguration(
            name: name, operatingSystem: .macOS, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1920, height: 1200, scale: 2),
            source: ImageSource(
                image: RestoreImage.catalogID, build: "26A434", version: "27.0.1", installedOn: installedOn),
            account: GuestAccount(user: "ana"))
        machine.lastBuild = lastRan
        try await world.store.update(machine)
        return machine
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

    func refusal(_ name: String, installedOn: String? = nil) -> ServiceError {
        .hardwareModelUnsupported(machine: name, installedOn: installedOn, runningOn: "27.0.1 (26A434)")
    }

    // Last run by build B, so ADR-0094 would save it first.
    @Test func aModelThisMacCannotRunIsRefusedBeforeAnythingIsSaved() async throws {
        let mac3 = try await macOS("mac3", lastRan: FakeInstalledApp.b)
        world.restoreImages.setHardwareModelRuns(false)

        await #expect(throws: refusal("mac3")) { try await start("mac3") }

        #expect(world.restoreImages.hardwareModelsAsked == [world.store.bundle(for: mac3.id).hardwareModel])
        #expect(launches(of: mac3) == 0)
        #expect(try await world.library.snapshots(of: mac3).isEmpty, "no snapshot of a first start on this version")
        #expect(try await world.library.machine(named: "mac3").lastBuild?.isIdentical(to: FakeInstalledApp.b) == true)
        #expect(try await status("mac3").state == .stopped)
        // It took no place: two others still start.
        world.restoreImages.setHardwareModelRuns(true)
        let (mac1, mac2) = (try await macOS("mac1"), try await macOS("mac2"))
        _ = try await world.run(mac1, worker: 7)
        _ = try await world.run(mac2, worker: 8)
        #expect(launches(of: mac1) == 1 && launches(of: mac2) == 1)
    }

    @Test func theModelsRefusalComesBeforeTheLimitAndTheLine() async throws {
        let (mac1, mac2) = (try await macOS("mac1"), try await macOS("mac2"))
        _ = try await world.run(mac1, worker: 7)
        _ = try await world.run(mac2, worker: 8)
        let mac3 = try await macOS("mac3")
        world.restoreImages.setHardwareModelRuns(false)

        await #expect(throws: refusal("mac3")) { try await start("mac3") }
        await #expect(throws: refusal("mac3")) { try await start("mac3", queue: true) }

        #expect(launches(of: mac3) == 0)
        let refused = try await status("mac3")
        #expect(refused.startWait == nil && refused.state == .stopped, "not in the line")
    }

    // Each of these would refuse the start with its own error, had the check come after it.
    @Test func theModelsRefusalComesBeforeTheHoldTheUpdateTheRoomAndThePlan() async throws {
        let mac = try await macOS("mac")
        await world.store.suspend(mac.id, UpdateWorld.suspension)
        world.bundleLock.setHolder(Int32(900), at: world.library.machineLock(of: mac.id))
        await world.store.setVolume(LibraryVolume(name: "Macintosh HD", available: 1 << 30, free: 1 << 30))
        world.update()
        world.restoreImages.setHardwareModelRuns(false)

        await #expect(throws: refusal("mac")) {
            try await world.supervisor.startMachine(named: "mac", options: StartOptions(withoutNetwork: true))
        }

        #expect(launches(of: mac) == 0)
        #expect(await world.store.suspensions[mac.id] == UpdateWorld.suspension)
    }

    @Test func aRevertsRefusalComesBeforeTheUpdateAndThePlace() async throws {
        let (mac1, mac2) = (try await macOS("mac1"), try await macOS("mac2"))
        _ = try await world.run(mac1, worker: 7)
        _ = try await world.run(mac2, worker: 8)
        let mac3 = try await macOS("mac3")
        let warm = SnapshotRecord(
            name: "warm", includesMemory: true, hostBuild: "26A434", hardware: mac3.hardware, networkPath: .direct)
        try await world.store.commitSnapshot(warm, screen: nil, of: mac3.id)
        world.update()
        world.restoreImages.setHardwareModelRuns(false)

        await #expect(throws: refusal("mac3")) { try await world.supervisor.revert("mac3", to: "warm") }

        #expect(await world.store.reverts.isEmpty)
        #expect(launches(of: mac3) == 0)
    }

    @Test func aRevertThatBootsAModelThisMacCannotRunIsRefusedBeforeItSaves() async throws {
        let mac = try await macOS("mac")
        let warm = SnapshotRecord(
            name: "warm", includesMemory: true, hostBuild: "26A434", hardware: mac.hardware, networkPath: .direct)
        let cold = SnapshotRecord(name: "cold", includesMemory: false, hardware: mac.hardware)
        try await world.store.commitSnapshot(warm, screen: nil, of: mac.id)
        try await world.store.commitSnapshot(cold, screen: nil, of: mac.id)
        world.restoreImages.setHardwareModelRuns(false)

        await #expect(throws: refusal("mac")) { try await world.supervisor.revert("mac", to: "warm") }

        #expect(try await world.library.snapshots(of: mac).map(\.id) == [warm.id, cold.id], "nothing saved first")
        #expect(await world.store.reverts.isEmpty)
        #expect(launches(of: mac) == 0)
        let asked = world.restoreImages.hardwareModelsAsked
        #expect(asked == [world.store.bundle(for: mac.id).hardwareModel])

        // A disk-only revert of a stopped machine boots nothing.
        _ = try await world.supervisor.revert("mac", to: "cold")
        #expect(world.restoreImages.hardwareModelsAsked == asked)
        #expect(await world.store.reverts.map(\.snapshot) == [cold.id])
        #expect(launches(of: mac) == 0)
        // The revert that was refused took no place.
        world.restoreImages.setHardwareModelRuns(true)
        let (mac1, mac2) = (try await macOS("mac1"), try await macOS("mac2"))
        _ = try await world.run(mac1, worker: 7)
        _ = try await world.run(mac2, worker: 8)
        #expect(launches(of: mac1) == 1 && launches(of: mac2) == 1)
    }

    @Test func aRefusalNamesBothMacOSVersionsWhenTheyDiffer() async throws {
        try await macOS("mac", installedOn: "27.2 (26C100)")
        world.restoreImages.setHardwareModelRuns(false)

        let error = await #expect(throws: ServiceError.self) { try await start("mac") }

        #expect(error == refusal("mac", installedOn: "27.2 (26C100)"))
        let explanation = try #require(error?.explanation)
        #expect(
            explanation.problem.description.hasSuffix(
                "It was installed on macOS 27.2 (26C100), and this Mac runs macOS 27.0.1 (26A434)."))
        #expect(explanation.suggestion == "Update this Mac in System Settings > General > Software Update.")
        #expect(explanation.actions.isEmpty && explanation.kind == .failed)
    }

    @Test func aSuspendedMachineIsRefusedToo() async throws {
        let mac = try await macOS("mac")
        await world.store.suspend(mac.id, UpdateWorld.suspension)
        world.restoreImages.setHardwareModelRuns(false)

        await #expect(throws: refusal("mac")) { try await start("mac") }

        #expect(await world.store.suspensions[mac.id] == UpdateWorld.suspension)
        #expect(await world.store.discardedSuspensions.isEmpty)
        #expect(try await status("mac").state == .suspended)
        #expect(launches(of: mac) == 0)
    }

    @Test func aModelThatCannotBeReadIsLeftToTheWorker() async throws {
        let mac = try await macOS("mac")
        world.restoreImages.setHardwareModelRuns(nil)

        #expect(try await start("mac").state == .starting)

        #expect(launches(of: mac) == 1)
        #expect(world.restoreImages.hardwareModelsAsked.count == 1)
    }

    // The worker checks again, for a file that changed after osmatesd's check.
    @Test func theWorkersRefusalReadsTheSame() async throws {
        let mac = try await macOS("mac", installedOn: "27.0 (26A100)")
        let job = try await world.jobs.startJob(
            .startMachine(name: "mac", readiness: .running, options: StartOptions()))
        try await eventually(timeout: .seconds(20)) { launches(of: mac) == 1 }
        _ = try await world.supervisor.checkIn(mac.id, worker: 7, control: FakeMachineControl())

        try await world.supervisor.report(
            WorkerReport(
                .failed, detail: StartFailure.hardwareModelUnsupported.description,
                startFailure: .hardwareModelUnsupported, worker: 7),
            for: mac.id)

        let expected = refusal("mac", installedOn: "27.0 (26A100)").explanation
        let failed = try await status("mac")
        #expect(failed.state == .failed && failed.failure == expected)
        #expect(failed.detail == expected.description)
        #expect(
            expected.suggestion == "Start mac on the Mac it was installed on, or make a new macOS machine here.")
        let ended = try await world.jobs.job(job.id, waiting: .seconds(10))
        #expect(ended.state == .failed && ended.failure?.explanation == expected)
    }

    // A throwaway run's clone is gone when its run ends: the refusal names the source, which the suggestion can start.
    @Test func aRunOfAModelThisMacCannotRunNamesItsSource() async throws {
        let base = try await macOS("base", installedOn: "27.0 (26A100)")
        world.restoreImages.setHardwareModelRuns(false)

        let job = try await world.jobs.startJob(
            .run(RunRequest(source: "base", process: GuestProcessRequest(["true"]))))
        let ended = try await world.jobs.job(job.id, waiting: .seconds(20))

        #expect(ended.state == .failed)
        let failure = try #require(ended.failure?.explanation)
        #expect(failure == refusal("base", installedOn: "27.0 (26A100)").explanation)
        #expect(failure.suggestion == "Start base on the Mac it was installed on, or make a new macOS machine here.")
        #expect(failure.actions.isEmpty)
        #expect(world.launcher.launched.isEmpty)
        try await eventually(timeout: .seconds(20)) {
            try await world.library.machines().map(\.id) == [base.id]
        }
    }

    // Only a macOS machine has a hardware model to ask about.
    @Test func aLinuxMachineIsNotAsked() async throws {
        let dev = try await world.createMachine()
        world.restoreImages.setHardwareModelRuns(false)

        #expect(try await start(dev.name).state == .starting)

        #expect(world.restoreImages.hardwareModelsAsked.isEmpty)
    }
}
