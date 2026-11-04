import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// The Storage pane's disk growth over the real supervisor and job queue with fakes (ADR-0088).
extension MachineSettingsModelTests {
    static let gibibyte: UInt64 = 1 << 30

    // A machine with a disk of `size`, on a volume with `available` for it.
    func machine(disk size: UInt64, available: UInt64?) async throws -> MachineConfiguration {
        var machine = try await machine()
        machine.diskSize = size
        try await store.update(machine)
        if let available {
            await store.setDiskUsage(DiskUsage(size: size, allocated: 10 << 30), of: machine.id)
            await store.setVolume(LibraryVolume(name: "Macintosh HD", available: available, free: available))
        }
        return machine
    }

    @Test func offersWholeGiBFromOneOverTheDiskToTheRoomThereIs() async throws {
        let machine = try await machine(disk: 64 * Self.gibibyte, available: 40_000_000_000)
        let storage = try await model(machine).storage
        #expect(storage.range == 65 * Self.gibibyte...101 * Self.gibibyte)
        #expect(storage.availability == .canGrow)
        #expect(storage.proposedSize == 65 * Self.gibibyte)
        storage.proposedSize = 101 * Self.gibibyte
        #expect(storage.stepped(by: 1) == 101 * Self.gibibyte)
        #expect(storage.stepped(by: -3) == 98 * Self.gibibyte)

        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 1 << 52, free: 1 << 52))
        #expect(try await model(machine).storage.range?.upperBound == 2048 * Self.gibibyte)
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 1 << 29, free: 1 << 29))
        let full = try await model(machine).storage
        #expect(full.range == nil && full.availability == .noRoom(available: 1 << 29))
    }

    // A disk of 2 TiB has no larger size, whatever room the Mac has.
    @Test func saysADiskAtTheLargestSizeCannotGrow() async throws {
        let largest = MachineConfiguration.maximumDiskSize
        let machine = try await machine(disk: largest, available: 1 << 52)
        let storage = try await model(machine).storage
        #expect(storage.range == nil && storage.availability == .atMaximum)
    }

    @Test func asksToStopARunningOrPausedMachineOnEitherEngine() async throws {
        let linux = try await machine()
        try await run(linux)
        #expect(try await model(linux).storage.availability == .stopFirst)
        try await supervisor.report(.paused, detail: "the person paused it", for: linux.id)
        #expect(try await model(linux).storage.availability == .stopFirst)

        let windows = try await windows("win", display: DisplaySpec(width: 1280, height: 800))
        _ = try await supervisor.startMachine(named: windows.name)
        #expect(try await model(windows).storage.availability == .stopFirst)
    }

    @Test func asksToResumeAndShutDownASuspendedMachine() async throws {
        let machine = try await machine()
        await store.suspend(
            machine.id,
            Suspension(
                savedAt: Date(timeIntervalSince1970: 1_790_000_100), hostBuild: "26A434", bytes: 1 << 30, flushed: true,
                networkPath: .direct)
        )
        #expect(try await model(machine).storage.availability == .suspended)
    }

    @Test func isBusyWhileTheDiskIsCompacted() async throws {
        let machine = try await machine()
        await store.holdCompactions()
        let job = try await jobs.startJob(.compactDisk(machine: "dev"))
        try await until { try await supervisor.info(of: "dev").compaction == job.id }
        #expect(try await model(machine).storage.availability == .busy(job.id))
        await store.releaseCompactions()
    }

    @Test func growsAStoppedMachinesDiskAndFollowsTheJob() async throws {
        let machine = try await machine(disk: 64 * Self.gibibyte, available: 1 << 40)
        let model = try await model(machine)
        let storage = model.storage
        storage.proposedSize = 72 * Self.gibibyte

        await storage.grow()

        #expect(storage.problem == nil)
        #expect(storage.result?.after == 72 * Self.gibibyte && storage.result?.askedGuestAgain == false)
        #expect(!storage.isGrowing && storage.progress == nil)
        #expect(try await supervisor.info(of: "dev").configuration?.diskSize == 72 * Self.gibibyte)
        #expect(await store.growths.map(\.plan.size) == [72 * Self.gibibyte])
        _ = await model.load()
        #expect(storage.currentSize == 72 * Self.gibibyte)
        #expect(storage.guestStep == .atNextStart)
    }

    @Test func refusesASmallerSizeItselfAndShowsTheJobsRefusal() async throws {
        let machine = try await machine(disk: 64 * Self.gibibyte, available: nil)
        let storage = try await model(machine).storage
        storage.proposedSize = 63 * Self.gibibyte
        await storage.grow()
        #expect(storage.problem as? DiskGrowthError == .smaller(current: 64 * Self.gibibyte))
        #expect(await store.growths.isEmpty)

        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 40 << 30, free: 40 << 30))
        storage.proposedSize = 128 * Self.gibibyte
        await storage.grow()
        let refusal = ServiceError.insufficientSpace(
            needed: 64 << 30, available: 40 << 30, volume: "Macintosh HD", purpose: .diskGrowth)
        #expect((storage.problem as? ServiceFailure)?.description == refusal.description)
        #expect(await store.growths.isEmpty)
    }

    @Test func showsTheGuestsStepAndAsksAgain() async throws {
        let machine = try await machine(disk: 64 * Self.gibibyte, available: nil)
        var failed = machine
        failed.partitionGrowth = PartitionGrowth(
            diskSize: 64 * Self.gibibyte, problem: "growpart exited with 2", retries: false, failures: 3)
        try await store.update(failed)
        let storage = try await model(machine).storage
        #expect(storage.guestStep == .failed(reason: "growpart exited with 2"))

        await storage.askGuestAgain()

        #expect(storage.result?.askedGuestAgain == true)
        #expect(await store.growths.isEmpty, "the image does not change")
        let pending = try await supervisor.info(of: "dev").configuration?.partitionGrowth
        #expect(pending == .pending(64 * Self.gibibyte))
    }

    // A growth from the command line and the guest's step reach the open window through osmatesd's events.
    @Test func followsAGrowthFromElsewhereAndTheGuestsStep() async throws {
        let machine = try await machine(disk: 64 * Self.gibibyte, available: nil)
        let model = try await model(machine)
        let running = Task { await model.run() }
        defer { running.cancel() }

        _ = try await jobs.startJob(.growDisk(machine: "dev", size: 72 * Self.gibibyte))
        try await until { model.storage.currentSize == 72 * Self.gibibyte }
        #expect(model.storage.guestStep == .atNextStart)

        try await run(machine)
        try await supervisor.record(
            .partitionGrown(volume: "/", size: 70 * Self.gibibyte, free: 60 * Self.gibibyte), for: machine.id)
        try await until { model.storage.guestStep == .none }
    }

    @Test func remembersTheStoragePane() async throws {
        let machine = try await machine()
        try await model(machine).pane = .storage
        #expect(try await model(machine).pane == .storage)
    }
}
