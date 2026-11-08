import Foundation
import OSMatesDomain
import Testing

// osmatesd moves the recovery container to the new end; the agent then grows the system container (ADR-0088).
extension IntegrationTests.MacOS {
    static let growth: UInt64 = 16 << 30

    struct Container {
        var reference: String
        var size: UInt64
    }

    func container(of name: String, in environment: IntegrationEnvironment) throws -> Container {
        let script = """
            /usr/sbin/diskutil info -plist / | /usr/bin/plutil -extract APFSContainerReference raw -o - - ; \
            /usr/sbin/diskutil info -plist / | /usr/bin/plutil -extract APFSContainerSize raw -o - -
            """
        let lines = try environment.guestOutput(name, "/bin/sh", "-c", script).split(whereSeparator: \.isNewline)
        return Container(reference: String(lines.first ?? ""), size: UInt64(lines.last ?? "") ?? 0)
    }

    func diskutil(_ name: String, _ arguments: [String], in environment: IntegrationEnvironment) throws -> [String: Any]
    {
        let text = try environment.guestOutput(name, ["/usr/sbin/diskutil"] + arguments)
        return try PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil) as? [String: Any] ?? [:]
    }

    // The volumes' roles of the container on disk0's last partition, which `diskutil apfs list` leaves out unless named.
    func rolesOnTheLastPartition(of name: String, in environment: IntegrationEnvironment) throws -> [String] {
        let disks =
            try diskutil(name, ["list", "-plist"], in: environment)["AllDisksAndPartitions"] as? [[String: Any]]
        let partitions =
            disks?.first { $0["DeviceIdentifier"] as? String == "disk0" }?["Partitions"] as? [[String: Any]]
        let last = try #require(partitions?.last?["DeviceIdentifier"] as? String)
        let container = try #require(
            disks?.first { disk in
                (disk["APFSPhysicalStores"] as? [[String: Any]])?.contains { $0["DeviceIdentifier"] as? String == last }
                    == true
            }?["DeviceIdentifier"] as? String, "no APFS container on \(last)")
        let listed = try diskutil(name, ["apfs", "list", "-plist", container], in: environment)
        let volumes = (listed["Containers"] as? [[String: Any]])?.first?["Volumes"] as? [[String: Any]] ?? []
        return volumes.flatMap { $0["Roles"] as? [String] ?? [] }
    }

    func growsTheDiskAndItsContainer(of name: String, bundle: MachineBundle, in environment: IntegrationEnvironment)
        async throws
    {
        let table = try IntegrationEnvironment.partitionTable(of: bundle.rootDisk)
        let types = table.ordered.map { PartitionType.name(of: $0.type) }
        print("Disk growth macOS: the new machine's partitions are \(types).")
        #expect(types.suffix(2) == ["Apple_APFS", "Apple_APFS_Recovery"], "\(types)")
        let recovery = try #require(table.ordered.last)
        let system = table.ordered[table.ordered.count - 2].blocks * table.sectorSize
        let size = try #require(try environment.info(of: name).configuration?.diskSize) + Self.growth

        let grew = try environment.run(
            environment.cli, "vm", "set", name, "--disk", "\(size >> 30)G", timeout: .seconds(1800))
        print("Disk growth macOS: \(grew.trimmingCharacters(in: .whitespacesAndNewlines))")
        #expect(grew.contains("after moving its recovery container to the disk's end"), "\(grew)")
        let moved = try IntegrationEnvironment.partitionTable(of: bundle.rootDisk)
        let last = try #require(moved.ordered.last)
        #expect(
            last.type == PartitionType.appleAPFSRecovery && last.blocks == recovery.blocks && last.id == recovery.id)
        #expect((moved.lastUsable + 1 - (last.last + 1)) * moved.sectorSize < 4096, "it ends at the disk's end")

        let mark = try environment.lastEvent(of: name)
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        let reference = try container(of: name, in: environment).reference
        #expect(
            try await environment.eventually(timeout: .seconds(600), every: .seconds(2)) {
                try environment.event("the guest's \(reference) grew to", of: name, after: mark) != nil
            }, "\((try? environment.events(of: name, after: mark)) ?? [])")
        let after = try container(of: name, in: environment)
        let list = try environment.guestOutput(name, "/usr/sbin/diskutil", "list", "disk0")
        print("Disk growth macOS: the system container is \(after.size) bytes; diskutil list disk0:\n\(list)")
        #expect(after.size >= system + (15 << 30), "the system container was \(system) bytes")
        let lines = list.split(whereSeparator: \.isNewline).filter { $0.contains("disk0s") }
        #expect(lines.last?.contains("Apple_APFS_Recovery") == true, "\(list)")
        let verified = try environment.exec(name, ["/usr/sbin/diskutil", "verifyDisk", "disk0"])
        print(
            "Disk growth macOS: diskutil verifyDisk disk0: \(String(decoding: verified.standardOutput, as: UTF8.self))")
        #expect(verified.exitCode == 0)
        let roles = try rolesOnTheLastPartition(of: name, in: environment)
        print("Disk growth macOS: the moved container's volumes have the roles \(roles).")
        #expect(roles.contains("Recovery"), "\(roles)")
        #expect(try environment.info(of: name).configuration?.partitionGrowth == nil)

        try environment.run(environment.cli, "vm", "stop", name)
        #expect(
            try await environment.eventually(timeout: .seconds(120)) {
                try environment.info(of: name).status.state == .stopped
            })
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        #expect(
            try await environment.eventually(timeout: .seconds(600)) {
                try environment.screenText(of: name).contains("Finder")
            }, "the desktop after the restart")
        try environment.run(environment.cli, "vm", "stop", name)
        #expect(
            try await environment.eventually(timeout: .seconds(120)) {
                try environment.info(of: name).status.state == .stopped
            })
    }
}
