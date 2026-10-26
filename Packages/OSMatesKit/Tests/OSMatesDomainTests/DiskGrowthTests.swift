import Foundation
import OSMatesDomain
import Testing

struct DiskGrowthTests {
    static let gibibyte: UInt64 = 1 << 30

    @Test func growsOnlyToALargerSizeInWholeMiBUpTo2TiB() throws {
        #expect(try DiskGrowth.validate(current: 64 * Self.gibibyte, requested: 72 * Self.gibibyte) == .grow)
        #expect(try DiskGrowth.validate(current: 64 * Self.gibibyte, requested: 64 * Self.gibibyte) == .askGuestAgain)
        #expect(throws: DiskGrowthError.smaller(current: 64 * Self.gibibyte)) {
            try DiskGrowth.validate(current: 64 * Self.gibibyte, requested: 63 * Self.gibibyte)
        }
        #expect(throws: DiskGrowthError.notWholeMiB) {
            try DiskGrowth.validate(current: 64 * Self.gibibyte, requested: 64 * Self.gibibyte + 512)
        }
        #expect(throws: DiskGrowthError.tooLarge(maximum: 2048 * Self.gibibyte)) {
            try DiskGrowth.validate(current: 64 * Self.gibibyte, requested: 2049 * Self.gibibyte)
        }
        #expect(
            DiskGrowthError.smaller(current: 64 * Self.gibibyte).description(of: "win")
                == "A disk only grows: win's is 64 GiB. Revert to a snapshot from before to get a smaller one.")
    }

    static func report(
        _ result: GuestDiskGrowth.Result = .grown, disk: UInt64 = 72 << 30, partition: UInt64 = (72 << 30) - (2 << 20),
        volume: UInt64? = nil, after: UInt64 = 1 << 20
    ) -> GuestDiskGrowth {
        GuestDiskGrowth(
            result: result, diskSize: disk, volume: "C:", partitionSize: partition,
            volumeSize: volume ?? partition / 100 * 98, volumeFree: 30 << 30, spaceAfter: after)
    }

    @Test func countsAGrowthOnAbsoluteValues() {
        let grown = PartitionGrowth.judge(Self.report(), expected: 72 << 30)
        #expect(grown == .grown(volume: "C:", size: ((72 << 30) - (2 << 20)) / 100 * 98, free: 30 << 30))
        // Whoever grew it, in however many calls: an answer that nothing grew passes on the same values.
        #expect(PartitionGrowth.judge(Self.report(.alreadyFills), expected: 72 << 30) == grown)
    }

    @Test func waitsForWhatIsShort() {
        guard case .waiting(let disk) = PartitionGrowth.judge(Self.report(disk: 64 << 30), expected: 72 << 30) else {
            Issue.record("a guest that sees the old size waits")
            return
        }
        #expect(disk == "the guest sees a disk of 64 GiB, not 72 GiB")
        guard case .waiting(let space) = PartitionGrowth.judge(Self.report(after: 20 << 20), expected: 72 << 30) else {
            Issue.record("20 MiB after the partition waits")
            return
        }
        #expect(space.contains("after the guest's system partition is in no partition"))
        let partition: UInt64 = 40 << 30
        let ext4 = Self.report(disk: 72 << 30, partition: partition, volume: partition / 10 * 8)
        guard case .waiting(let volume) = PartitionGrowth.judge(ext4, expected: 72 << 30) else {
            Issue.record("a volume of 80% of its partition waits")
            return
        }
        #expect(volume == "the guest's system volume is 32 GiB of its 40 GiB partition")
    }

    @Test func takesTheGuestsOwnVerdicts() {
        var report = Self.report(.cannotGrow)
        report.reason = "the root file system is on device-mapper"
        #expect(
            PartitionGrowth.judge(report, expected: 72 << 30) == .failed("the root file system is on device-mapper"))
        report.result = .toolFailed
        report.reason = "growpart exited with 2"
        #expect(PartitionGrowth.judge(report, expected: 72 << 30) == .toolFailed("growpart exited with 2"))
        report.result = .notYet
        report.reason = "cloud-init has not finished after 2 minutes"
        #expect(
            PartitionGrowth.judge(report, expected: 72 << 30)
                == .waiting("cloud-init has not finished after 2 minutes"))
    }

    @Test func stopsRetryingAtTheThirdToolFailure() throws {
        var growth = PartitionGrowth.pending(72 << 30)
        #expect(growth.retries && growth.failures == 0)
        growth = try #require(growth.recording(.waiting("not yet")))
        #expect(growth.retries && growth.failures == 0 && growth.problem == "not yet")
        growth = try #require(growth.recording(.toolFailed("growpart exited with 2")))
        growth = try #require(growth.recording(.toolFailed("growpart exited with 2")))
        #expect(growth.retries && growth.failures == 2)
        growth = try #require(growth.recording(.waiting("cloud-init")))
        #expect(growth.failures == 2, "a wait keeps the count")
        growth = try #require(growth.recording(.toolFailed("growpart exited with 2")))
        #expect(!growth.retries && growth.failures == 3)
        #expect(growth.recording(.grown(volume: "/", size: 1, free: 1)) == nil)
    }

    @Test func aGuestThatCannotGrowStopsAtOnce() throws {
        let growth = try #require(PartitionGrowth.pending(72 << 30).recording(.failed("LVM")))
        #expect(!growth.retries && growth.problem == "LVM" && growth.failures == 0)
    }

    // The worker's event says what it saw; osmatesd says whether a later start tries again.
    @Test func carriesTheOutcomeInTheEvent() {
        let outcomes: [PartitionGrowthOutcome] = [
            .grown(volume: "/", size: 40 << 30, free: 30 << 30), .waiting("not yet"), .toolFailed("2"), .failed("LVM"),
        ]
        for outcome in outcomes {
            let retrying = outcome != .failed("LVM")
            #expect(PartitionGrowthOutcome(outcome.event(retrying: retrying)) == outcome)
        }
        #expect(
            VirtualMachineEvent.Kind.partitionGrown(volume: "C:", size: 75_269_464_064, free: 33_500_000_000)
                .description == "the guest's C: grew to 70.1 GiB, 31.2 GiB free")
        #expect(PartitionGrowthOutcome(.diskGrown(size: 1)) == nil)
    }

    @Test func aPendingGrowthReachesTheSpecWhileItRetries() {
        var machine = MachineConfiguration(
            name: "dev", cpuCount: 2, memorySize: 2 << 30, diskSize: 72 << 30, network: nil,
            account: GuestAccount(user: "dat"))
        let bundle = MachineBundle(library: URL(filePath: "/tmp"), id: machine.id)
        #expect(machine.spec(in: bundle).partitionGrowth == nil)
        machine.partitionGrowth = .pending(72 << 30)
        #expect(machine.spec(in: bundle).partitionGrowth == 72 << 30)
        machine.partitionGrowth?.retries = false
        #expect(machine.spec(in: bundle).partitionGrowth == nil)
    }

    @Test func keepsTheGrowthInConfigAndSnapshots() throws {
        var machine = MachineConfiguration(
            name: "dev", cpuCount: 2, memorySize: 2 << 30, diskSize: 72 << 30, network: nil,
            account: GuestAccount(user: "dat"))
        machine.partitionGrowth = PartitionGrowth(diskSize: 72 << 30, problem: "not yet", retries: true, failures: 1)
        #expect(try MachineConfiguration.decode(machine.encoded()) == machine)
        let snapshot = SnapshotRecord(
            name: "before", includesMemory: false, hardware: machine.hardware, partitionGrowth: machine.partitionGrowth)
        #expect(try SnapshotRecord.decode(snapshot.encoded()) == snapshot)
    }

    @Test func namesTheJob() {
        let request = JobRequest.growDisk(machine: "win", size: 72 << 30)
        #expect(request.kind == .growDisk && request.kind.rawValue == "grow-disk")
        #expect(request.summary == "Grow the disk of win to 72 GiB")
        #expect(request.machine == "win")
    }
}
