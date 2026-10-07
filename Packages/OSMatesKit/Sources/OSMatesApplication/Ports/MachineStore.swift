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
