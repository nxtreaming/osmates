import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// The agent makes WinRE's partition again at the disk's end, as KB5028997 does, before it extends C: (ADR-0088).
extension IntegrationTests.Windows {
    static let windowsRecovery = "{de94bba4-06d1-4d40-a16a-bfd50179d6ac}"
    static let growth: UInt64 = 8 << 30

    struct GuestDisk: Decodable, Equatable, CustomStringConvertible {
        struct Partition: Decodable, Equatable {
            var number: Int
            var offset: UInt64
            var size: UInt64
            var type: String
        }

        var disk: UInt64
        var c: UInt64
        var volume: UInt64
        var partitions: [Partition]

        var description: String {
            "disk \(disk), C: \(c) (volume \(volume)), "
                + partitions.map { "\($0.number) \($0.type) at \($0.offset) of \($0.size)" }.joined(separator: "; ")
        }
    }

    static let guestDisk = """
        $c = Get-Partition -DriveLetter C; $d = Get-Disk -Number $c.DiskNumber; \
        $p = @(Get-Partition -DiskNumber $d.Number | Sort-Object Offset | % { [pscustomobject]@{ \
        number=[int]$_.PartitionNumber; offset=[uint64]$_.Offset; size=[uint64]$_.Size; type=[string]$_.GptType } }); \
        [pscustomobject]@{disk=[uint64]$d.Size; c=[uint64]$c.Size; volume=[uint64](Get-Volume -DriveLetter C).Size; \
        partitions=$p} | ConvertTo-Json -Compress -Depth 3
        """

    func guestDisk(of name: String, in environment: IntegrationEnvironment) throws -> GuestDisk {
        let output = try environment.guestOutput(name, "powershell.exe", "-NoProfile", "-Command", Self.guestDisk)
        return try JSONDecoder().decode(GuestDisk.self, from: Data(output.utf8))
    }

    // Whether `reagentc /info` says Enabled, and the partition its location names, as the agent reads it.
    func winRE(of name: String, in environment: IntegrationEnvironment) throws -> (enabled: Bool, partition: Int?) {
        let info = try environment.guestOutput(name, "reagentc.exe", "/info")
        let enabled = info.split(whereSeparator: \.isNewline).contains {
            $0.contains("Windows RE status") && $0.contains("Enabled")
        }
        let partition = info.lowercased().firstMatch(of: /harddisk\d+\\partition(\d+)/).flatMap { Int($0.1) }
        print("Windows: reagentc /info of \(name): \(enabled ? "Enabled" : "Disabled") on partition \(partition ?? 0).")
        return (enabled, partition)
    }

    func fullProtection(
        of name: String, in environment: IntegrationEnvironment, within limit: Duration,
        since started: ContinuousClock.Instant = .now
    ) async throws -> Encryption? {
        var encryption: Encryption?
        _ = try await environment.eventually(timeout: limit, every: .seconds(5)) {
            encryption = try self.encryption(of: name, in: environment)
            return encryption?.protection == "On" && encryption?.encrypted == 100
        }
        let waited = ContinuousClock.now - started
        let status = ((try? environment.guestOutput(name, "manage-bde.exe", "-status", "C:")) ?? "")
            .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("Conversion Status") || $0.hasPrefix("Percentage") || $0.hasPrefix("Protection") }
        let state = encryption.map { "\($0.protection), \($0.encrypted)%, \($0.volume)" } ?? "unread"
        print(
            "Windows: BitLocker of C: \(state) after \(waited); "
                + "manage-bde: \(status.joined(separator: "; ")).")
        return encryption
    }

    func growsTheDiskAndC(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let disk = try run.bundle.rootDisk
        let room =
            try disk.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage ?? 0
        guard UInt64(max(room, 0)) >= Self.growth + HostRoom.toRun else {
            throw UnmetNeed(
                description: "disk-grow needs \(Self.growth >> 30) GiB for the growth and \(HostRoom.toRun >> 30) GiB "
                    + "to run; the volume has \(room >> 30) GiB")
        }
        try await run.answers()
        let before = try guestDisk(of: name, in: environment)
        let winre = try winRE(of: name, in: environment)
        let protection = try encryption(of: name, in: environment).protection
        print("Windows: before the growth, \(before); BitLocker \(protection).")
        let recovery = try #require(before.partitions.last, "\(before)")
        #expect(recovery.type == Self.windowsRecovery, "\(before)")
        #expect(winre.enabled && winre.partition == recovery.number)
        let size = before.disk + Self.growth
        let snapshot = "before-grow-\(run.id)"
        try environment.run(environment.cli, "snapshot", "create", name, "--name", snapshot)
        let running = environment.failure(["vm", "set", name, "--disk", "\(size >> 30)G"])
        #expect(
            running?.contains("\(name) runs, and a disk grows only while its machine is stopped.") == true
                && running?.contains("To shut down \(name): osmates vm stop \(name)") == true,
            "\(running ?? "it grew a running machine's disk")")

        try await run.stops()
        let table = try IntegrationEnvironment.partitionTable(of: disk)
        let started = ContinuousClock.now
        let grew = try environment.run(environment.cli, "vm", "set", name, "--disk", "\(size >> 30)G")
        print("Windows: \(grew.trimmingCharacters(in: .whitespacesAndNewlines)) (\(ContinuousClock.now - started)).")
        let smaller = environment.failure(["vm", "set", name, "--disk", "\((before.disk >> 30) - 1)G"])
        #expect(smaller?.contains("A disk only grows") == true, "\(smaller ?? "it shrank")")
        let mark = try environment.lastEvent(of: name)
        try await run.startsAlone(name, "--wait", "agent")
        let connected = ContinuousClock.now
        #expect(
            try await environment.eventually(timeout: .seconds(300), every: .seconds(2)) {
                try environment.event("the guest's C: grew to", of: name, after: mark) != nil
            }, "\((try? environment.events(of: name, after: mark)) ?? [])")
        let growthSeen = ContinuousClock.now
        let took = growthSeen - connected

        let after = try guestDisk(of: name, in: environment)
        print("Windows: \(took) after the agent connected, \(after).")
        #expect(after.disk == size)
        #expect(after.c >= before.c + Self.growth / 10 * 9, "C: grew from \(before.c) to \(after.c)")
        let moved = try #require(after.partitions.last, "\(after)")
        #expect(moved.type == Self.windowsRecovery && moved.size == recovery.size, "\(after)")
        #expect(moved.offset + moved.size >= size - (16 << 20), "WinRE ends the disk: \(after)")
        let winreAfter = try winRE(of: name, in: environment)
        #expect(winreAfter.enabled && winreAfter.partition == moved.number)
        // Off and EncryptionSuspended until BitLocker encrypts the space C: gained, by itself in this boot (ADR-0088).
        let afterGrowth = try await fullProtection(of: name, in: environment, within: .seconds(300), since: growthSeen)
        #expect(afterGrowth?.protection == "On" && afterGrowth?.encrypted == 100, "after the growth")
        #expect(try environment.info(of: name).configuration?.partitionGrowth == nil)

        // The table Windows wrote, read on the host: WinRE's entry kept its type, identifier and attributes.
        try await run.stops()
        let grown = try IntegrationEnvironment.partitionTable(of: disk)
        let old = try #require(table.ordered.last)
        let new = try #require(grown.ordered.last)
        #expect(new.type == PartitionType.windowsRecovery && new.blocks == old.blocks)
        #expect(new.attributes == old.attributes && new.attributes == 0x8000_0000_0000_0001)
        #expect(grown.alternate == size / grown.sectorSize - 1)
        print(
            "Windows: the host reads WinRE at blocks \(new.first)...\(new.last), attributes "
                + "0x\(String(new.attributes, radix: 16)), backup header at \(grown.alternate).")
        try await run.startsAlone(name)
        let outcome = try await startOutcome(of: name, in: environment)
        #expect(outcome == .bootedWindows, "the restart \(String(describing: outcome))")
        try await run.answers()
        let afterRestart = try await fullProtection(of: name, in: environment, within: .seconds(60))
        #expect(afterRestart?.protection == "On" && afterRestart?.encrypted == 100, "after the restart")

        try await run.stops()
        let reverted = try environment.run(environment.cli, "snapshot", "revert", name, snapshot)
        #expect(try environment.info(of: name).configuration?.diskSize == before.disk)
        try await run.answers()
        let back = try guestDisk(of: name, in: environment)
        print("Windows: after the revert, \(back).")
        #expect(back == before)
        let winreBack = try winRE(of: name, in: environment)
        #expect(winreBack.enabled == winre.enabled && winreBack.partition == winre.partition)
        try environment.run(environment.cli, "snapshot", "delete", name, snapshot)
        if let saved = reverted.firstMatch(of: /snapshot "([^"]+)"/)?.1 {
            try environment.run(environment.cli, "snapshot", "delete", name, String(saved))
        }
        run.note(
            "C: grew by \((after.c - before.c) >> 20) MiB \(took) after the agent connected; WinRE on at the end")
    }
}
