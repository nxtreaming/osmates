import Foundation
import OSMatesDomain

/// The library of machine bundles (ADR-0014). Only `osmatesd` changes it.
public protocol MachineStore: Sendable {
    /// Every machine whose configuration can be read.
    func machines() async throws -> [MachineConfiguration]
    /// Creates a bundle: the configuration, a root disk cloned from `baseImage` and grown to the configured size,
    /// and the cloud-init seed. The bundle appears whole or not at all.
    func create(_ configuration: MachineConfiguration, rootDiskFrom baseImage: URL, seed: CloudInitSeed) async throws
        -> MachineBundle
    func delete(_ id: VirtualMachineID) async throws
    func bundle(for id: VirtualMachineID) -> MachineBundle

    /// The machine's snapshots, oldest first (ADR-0013).
    func snapshots(of id: VirtualMachineID) async throws -> [SnapshotRecord]
    /// Copies a stopped machine's disk and EFI variable store into the staging folder of a new snapshot.
    func stageSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async throws
    /// Writes the manifest into a staged snapshot and moves it into place, so that it appears whole.
    func commitSnapshot(_ record: SnapshotRecord, of id: VirtualMachineID) async throws
    /// Removes what a snapshot that failed left in its staging folder.
    func discardStagedSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async
    func deleteSnapshot(_ snapshot: UUID, of id: VirtualMachineID) async throws
    /// Replaces the stopped machine's disk and EFI variable store with the snapshot's copies.
    func revert(_ id: VirtualMachineID, to snapshot: UUID) async throws
}

/// Downloads, verifies and keeps the base images that root disks are cloned from (ADR-0015).
public protocol ImageProvider: Sendable {
    /// A read-only RAW disk image made from `image`, downloaded and verified the first time it is needed.
    func baseImage(of image: GuestImage) async throws -> BaseImage
}

/// A cached base image.
public struct BaseImage: Hashable, Sendable {
    public var url: URL
    /// The digest of the file that was downloaded, as the vendor lists it.
    public var digest: FileDigest

    public init(url: URL, digest: FileDigest) {
        self.url = url
        self.digest = digest
    }
}

/// The host's DNS configuration, which a guest falls back on when the NAT gateway does not answer DNS (ADR-0015).
public protocol HostResolvers: Sendable {
    /// The IPv4 name servers the host uses that a guest can reach: not loopback or link-local addresses.
    func nameservers() -> [IPv4Address]
}
