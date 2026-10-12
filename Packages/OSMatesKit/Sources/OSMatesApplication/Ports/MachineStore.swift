import Foundation
import OSMatesDomain

public protocol MachineStore: Sendable {
    var library: URL { get }
    func machines() async throws -> [MachineConfiguration]
    func create(_ configuration: MachineConfiguration, rootDiskFrom baseImage: URL, seed: CloudInitSeed) async throws
        -> MachineBundle
    // Replaces the seed of a stopped machine, so that it carries the current guest agent.
    func writeSeed(_ seed: CloudInitSeed, for id: VirtualMachineID) async throws
    func delete(_ id: VirtualMachineID) async throws
    func bundle(for id: VirtualMachineID) -> MachineBundle
    func update(_ configuration: MachineConfiguration) async throws
    // A new machine with the files of another, as they are in its bundle or in `files`, a snapshot of it. The clone
    // gets no machine identifier, so the engine makes a new one on its first start.
    func clone(
        _ configuration: MachineConfiguration, from source: VirtualMachineID, files: SnapshotFiles?,
        seed: CloudInitSeed?
    ) async throws -> MachineBundle

    // A machine whose system is installed into it starts in a staging bundle, which appears in the library once
    // the installation succeeds.
    func stage(_ configuration: MachineConfiguration) async throws -> MachineBundle
    // A staged Windows machine, with its firmware and what Setup reads: the installation media and the answer file.
    func stageWindows(
        _ configuration: MachineConfiguration, firmware: UEFIFirmware, installationMedia: URL,
        answerFile: WindowsAnswerFile
    ) async throws -> MachineBundle
    func commitStaged(_ id: VirtualMachineID) async throws
    func discardStaged(_ id: VirtualMachineID) async
    // What a machine has written to the serial console log that its spec names.
    func console(of spec: VirtualMachineSpec) -> String

    func snapshots(of id: VirtualMachineID) async throws -> [SnapshotRecord]
    func stageSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async throws
    func commitSnapshot(_ record: SnapshotRecord, of id: VirtualMachineID) async throws
    func discardStagedSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async
    func deleteSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async throws
    func revert(_ id: VirtualMachineID, to snapshot: UUID) async throws
}

public protocol ImageProvider: Sendable {
    var directory: URL { get }
    func baseImage(of image: GuestImage) async throws -> BaseImage
    // A local file for the restore image, downloaded the first time when it is on the network.
    func restoreImage(_ image: RestoreImage) async throws -> URL
    func firmware(_ package: FirmwarePackage) async throws -> UEFIFirmware
}

public protocol RestoreImageCatalog: Sendable {
    // The newest macOS this Mac can run, from Apple.
    func latest() async throws -> RestoreImage
    func image(at file: URL) async throws -> RestoreImage
}

public protocol SecretStore: Sendable {
    func store(_ secret: String, for key: String) throws
    func secret(for key: String) throws -> String?
    func removeSecret(for key: String) throws
}

public struct BaseImage: Hashable, Sendable {
    public var url: URL
    public var digest: FileDigest

    public init(url: URL, digest: FileDigest) {
        self.url = url
        self.digest = digest
    }
}

public protocol HostResolvers: Sendable {
    func nameservers() -> [IPv4Address]
}
