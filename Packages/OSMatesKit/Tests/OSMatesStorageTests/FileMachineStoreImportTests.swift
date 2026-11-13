import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Testing

// The disks an import brought go with the machine's snapshots, reverts, clones and deletes, each system stages what it
// starts from, and an export reads an unlinked clone (ADR-0147).
extension FileMachineStoreTests {
    // A library Linux machine with two data disks of their own bytes.
    func machineWithDataDisks() async throws -> (MachineConfiguration, MachineBundle) {
        var machine = configuration(name: "data")
        machine.dataDisks = [
            DataDisk(file: "disk-2.img", size: 1 << 20, from: "data1.vmdk"),
            DataDisk(file: "disk-3.img", size: 1 << 20, from: "data2.vmdk"),
        ]
        let bundle = try await store.create(machine, rootDiskFrom: baseImage, seed: seed)
        try Data(repeating: 2, count: 1 << 20).write(to: bundle.dataDisk(2))
        try Data(repeating: 3, count: 1 << 20).write(to: bundle.dataDisk(3))
        return (machine, bundle)
    }

    @Test func snapshotsAndRevertsTakeDataDisks() async throws {
        let (machine, bundle) = try await machineWithDataDisks()
        let record = try await snapshot("before", of: machine)
        #expect(try Data(contentsOf: bundle.snapshot(record.id).dataDisk(2)) == Data(repeating: 2, count: 1 << 20))
        try Data(repeating: 9, count: 1 << 20).write(to: bundle.dataDisk(2))
        try Data(repeating: 9, count: 1 << 20).write(to: bundle.dataDisk(3))

        try await store.revert(machine.id, to: record.id)

        #expect(try Data(contentsOf: bundle.dataDisk(2)) == Data(repeating: 2, count: 1 << 20))
        #expect(try Data(contentsOf: bundle.dataDisk(3)) == Data(repeating: 3, count: 1 << 20))
    }

    @Test func clonesAndDeletesTakeDataDisks() async throws {
        let (machine, bundle) = try await machineWithDataDisks()
        var clone = machine
        clone.id = VirtualMachineID()
        clone.name = "copy"
        let copied = try await store.clone(
            clone, from: machine.id, files: nil, seed: .cloudInit(seed), outOfBackups: false)
        #expect(try Data(contentsOf: copied.dataDisk(2)) == Data(repeating: 2, count: 1 << 20))
        #expect(try Data(contentsOf: copied.dataDisk(3)) == Data(repeating: 3, count: 1 << 20))
        let usage = await store.dataDiskUsage(of: machine.id, machine.dataDisks ?? [])
        #expect(usage.map(\.number) == [2, 3] && usage.map(\.from) == ["data1.vmdk", "data2.vmdk"])
        #expect(usage.allSatisfy { $0.size == 1 << 20 && $0.allocated > 0 })

        try await store.delete(machine.id)
        #expect(!FileManager.default.fileExists(atPath: bundle.dataDisk(2).path))
    }

    @Test func stagesEachSystemsImport() async throws {
        let (store, _) = try importingStore()
        for system in [GuestOperatingSystem.linux, .macOS] {
            var machine = configuration(name: "imported-\(system.rawValue.lowercased())")
            machine.operatingSystem = system
            if system == .macOS {
                machine.display = DisplaySpec(width: 1920, height: 1200)
            }
            try await store.beginCreation(
                MachineCreation(
                    id: machine.id,
                    request: MachineRequest(
                        name: machine.name, image: try #require(MachineTemplate.imported(for: system)).id, cpuCount: 2,
                        memorySize: 4 << 30, diskSize: 8 << 30)))
            let staging = try await store.stageImport(machine, windows: nil)
            #expect(FileManager.default.fileExists(atPath: staging.agentDisc.path) == (system == .linux))
            #expect(!FileManager.default.fileExists(atPath: staging.variableStore.path))
            #expect(!FileManager.default.fileExists(atPath: staging.tpmState.path))
        }
    }

    @Test func theExportCloneIsUnlinkedOnceOpen() async throws {
        let (machine, bundle) = try await machineWithDataDisks()
        let job = JobID()
        let clone = try await store.cloneDiskForExport(of: machine.id, disk: 2, job: job)
        defer { try? clone.close() }
        #expect(!FileManager.default.fileExists(atPath: bundle.exportClone(job).path))
        #expect(try clone.readToEnd() == Data(repeating: 2, count: 1 << 20))
        let root = try await store.cloneDiskForExport(of: machine.id, disk: 1, job: JobID())
        defer { try? root.close() }
        #expect(try root.readToEnd() == Data(contentsOf: bundle.rootDisk))
        try Data(repeating: 7, count: 1 << 20).write(to: bundle.dataDisk(2))
        try clone.seek(toOffset: 0)
        #expect(try clone.read(upToCount: 4) == Data(repeating: 2, count: 4), "a clone, not the disk")
    }

    @Test func sweepsAnExportCloneAtStart() async throws {
        let (_, bundle) = try await machineWithDataDisks()
        let left = bundle.exportClone(JobID())
        try Data(repeating: 1, count: 8192).write(to: left)

        await store.reclaim(leftBefore: try await startedAfter())
        await store.trash.settle()

        #expect(!FileManager.default.fileExists(atPath: left.path))
        #expect(FileManager.default.fileExists(atPath: bundle.dataDisk(2).path))
    }
}
