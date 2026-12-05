import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesStorage

// A cold start reads the root disk's tables and ESP for a loader, through the bundle's own file (ADR-0204).
extension FileMachineStoreTests {
    func machine(_ name: String = "dev", withDisk disk: Data) async throws -> VirtualMachineID {
        let configuration = configuration(name: name)
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try disk.write(to: bundle.rootDisk)
        return configuration.id
    }

    static func linuxDisk(_ files: [SyntheticDisk.File]) -> Data {
        let esp = SyntheticDisk.fat(sectors: 40 << 11, kind: .fat32, files: files).bytes
        return SyntheticDisk.gpt(
            size: 48 << 20,
            partitions: [
                SyntheticDisk.Partition(type: PartitionType.efiSystem, start: 2048, volume: esp),
                SyntheticDisk.Partition(
                    type: PartitionType.linuxFilesystem, start: 2048 + (40 << 11), volume: Data(count: 1 << 20)),
            ])
    }

    @Test func readsTheRootDiskForALoader() async throws {
        let empty = try await machine(withDisk: Self.linuxDisk([]))
        #expect(await store.rootDiskHoldsLoader(of: empty) == false)

        let installed = try await machine("installed", withDisk: Self.linuxDisk([SyntheticDisk.arm64Loader]))
        #expect(await store.rootDiskHoldsLoader(of: installed) == true)
    }

    @Test func cannotTellWithoutTheDiskOrThroughALink() async throws {
        let id = try await machine(withDisk: Self.linuxDisk([]))
        let disk = store.bundle(for: id).rootDisk
        let elsewhere = root.appending(path: "elsewhere.img")
        try FileManager.default.moveItem(at: disk, to: elsewhere)
        #expect(await store.rootDiskHoldsLoader(of: id) == nil)

        try FileManager.default.createSymbolicLink(at: disk, withDestinationURL: elsewhere)
        #expect(await store.rootDiskHoldsLoader(of: id) == nil)
    }
}
