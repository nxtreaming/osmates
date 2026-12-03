import Foundation
import OSMatesDomain

// One repository of an OCI registry through the endpoints of the distribution spec 1.1, as one credential reaches it.
// Each call fails with `ServiceError.imageTransfer` for what the registry answered (ADR-0186).
public protocol ImageRegistry: Sendable {
    func hasBlob(_ digest: OCIDigest) async throws -> Bool
    // The spec's monolithic upload: a POST for the session, then one PUT of the bytes with their digest.
    func upload(_ data: Data, digest: OCIDigest) async throws
    func putManifest(_ data: Data, mediaType: String, tag: String) async throws
    // At most `limit` bytes; a manifest named by digest is checked against it.
    func manifest(_ reference: String, limit: Int) async throws -> FetchedManifest
    // Exactly `size` bytes, or it throws; the caller checks their digest.
    func blob(_ digest: OCIDigest, size: UInt64) async throws -> Data
    // The repository's tags in the registry's order, at most `limit` (ADR-0197).
    func tags(limit: Int) async throws -> [String]
    // The manifests that name `digest` as their subject with `artifactType`: the referrers API, or its tag schema on a
    // registry without one.
    func referrers(of digest: OCIDigest, artifactType: String) async throws -> [OCIDescriptor]
}

public protocol ImageRegistries: Sendable {
    func repository(_ reference: RegistryReference, credential: RegistryCredential?) -> any ImageRegistry
}

// The person's logins to registries, which `osmates` reads where the person runs it: Docker's config.json and its
// credential helpers (ADR-0186).
public protocol RegistryCredentialSource: Sendable {
    // Nil when the person has no login there.
    func credential(for reference: RegistryReference) async throws -> RegistryCredential?
}

// A template's files as a push reads them: clones opened in its settings turn, which nothing changes meanwhile.
public protocol OpenedTemplateFiles: Sendable {
    var files: [MachineImageFile] { get }
    // Nil when the range holds only zeros, as a hole reads.
    func read(_ path: String, at offset: UInt64, length: UInt64) async throws -> Data?
}

// A pull's files until they join the library, kept for the next pull of the same manifest.
public struct PartialPull: Hashable, Sendable {
    public var digest: OCIDigest
    // The chunks an earlier pull of it wrote, which this pull reads back before it keeps them.
    public var written: Set<MachineImageChunk>

    public init(digest: OCIDigest, written: Set<MachineImageChunk> = []) {
        self.digest = digest
        self.written = written
    }
}

// The library's side of pushes and pulls (ADR-0186).
public protocol MachineImageFiles: Sendable {
    // The files a template's image carries, cloned in its bundle and opened: nothing of them stays once they close.
    func open(_ machine: VirtualMachineID, job: JobID) async throws -> any OpenedTemplateFiles
    // A pull's folder on the startup volume, made with each file at its size, or found again with what an earlier pull
    // of the same manifest wrote; other pulls' folders go to the trash.
    func beginPull(_ digest: OCIDigest, files: [MachineImageFile]) async throws -> PartialPull
    // Whether the pull's file holds the chunk's bytes, read back and hashed.
    func holds(_ chunk: MachineImageChunk, in pull: PartialPull) async throws -> Bool
    // Writes checked bytes at their place and records them; a volume that fills throws `VolumeFilled`.
    func write(_ data: Data, as chunk: MachineImageChunk, in pull: PartialPull) async throws
    // The folder joins the startup volume's library as the template's bundle.
    func commit(_ pull: PartialPull, as template: MachineConfiguration) async throws
}

// The repositories the person names for `template list --remote` and the creator, kept by osmatesd; the organization's
// ImageRepositories key wins over them (ADR-0197).
public protocol ImageRepositorySettings: Sendable {
    func repositories() async -> [RegistryReference]
    func setRepositories(_ repositories: [RegistryReference]) async throws
}

// The organization's images, as osmatesd lists them for the app and the command line (ADR-0197).
public protocol OrganizationImageService: Sendable {
    func imageRepositories() async throws -> ImageRepositoryList
    // An empty list clears the person's; the organization's is refused by its key.
    func setImageRepositories(_ repositories: [RegistryReference]) async throws -> ImageRepositoryList
    // `credentials` by registry, `host[:port]`, as the person's Docker logins give them.
    func organizationImages(credentials: [String: RegistryCredential]) async throws -> OrganizationImageListing
}
