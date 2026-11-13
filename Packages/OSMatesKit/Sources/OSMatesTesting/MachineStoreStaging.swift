import Foundation
import OSMatesApplication
import OSMatesDomain

// For store tests that are not about backups; osmatesd passes the setting (ADR-0124).
extension MachineStore {
    public func beginCreation(_ creation: MachineCreation) async throws {
        try await beginCreation(creation, outOfBackups: false)
    }

    public func clone(
        _ configuration: MachineConfiguration, from source: VirtualMachineID, files: SnapshotFiles?,
        seed: CloudInitSeed?
    ) async throws -> MachineBundle {
        try await clone(
            configuration, from: source, files: files, seed: seed.map(MachineSeed.cloudInit), outOfBackups: false)
    }

    public func stage(
        _ configuration: MachineConfiguration, rootDiskFrom baseImage: URL, seed: CloudInitSeed, firmware: UEFIFirmware?
    ) async throws {
        try await stage(configuration, rootDiskFrom: baseImage, seed: .cloudInit(seed), firmware: firmware)
    }
}
