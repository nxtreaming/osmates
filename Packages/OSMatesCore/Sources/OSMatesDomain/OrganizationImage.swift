import Foundation

// A repository of an organization's images: `registry/repository`, without a tag or a digest (ADR-0197).
public enum ImageRepository {
    // Most repositories a list holds, the organization's or the person's.
    public static let most = 32

    public static func parse(_ text: String) -> Result<RegistryReference, ImageRepositoryError> {
        let reference: RegistryReference
        do {
            reference = try RegistryReference(parsing: text.trimmingCharacters(in: .whitespaces))
        } catch {
            return .failure(.name(error.description))
        }
        guard reference.tag == nil, reference.digest == nil else { return .failure(.tagged(text)) }
        return .success(reference)
    }

    // Whether an image's name is in one of them.
    public static func contains(_ repositories: [RegistryReference], _ image: RegistryReference) -> Bool {
        repositories.contains { $0.registry == image.registry && $0.repository == image.repository }
    }
}

public enum ImageRepositoryError: Error, Hashable, Sendable, CustomStringConvertible {
    case name(String)
    case tagged(String)
    case tooMany

    public var description: String {
        switch self {
        case .name(let reason): reason
        case .tagged(let text): "\(text) names a tag or a digest: give the repository alone, as ghcr.io/acme/base"
        case .tooMany: "a list holds at most \(ImageRepository.most) repositories"
        }
    }
}

// The repositories `template list --remote` and the creator read: the organization's when it names them, else the
// person's, and what the organization requires of the images (ADR-0197).
public struct ImageRepositoryList: Codable, Hashable, Sendable {
    public var repositories: [String]
    // The organization's, through ImageRepositories, which the person can't change.
    public var managed: Bool
    // False: new machines come only from templates pulled from the organization's repositories.
    public var otherSourcesAllowed: Bool
    // The IDs of the keys every pull needs a signature by; nil when the organization names none.
    public var signingKeys: [String]?

    public init(repositories: [String], managed: Bool, otherSourcesAllowed: Bool = true, signingKeys: [String]? = nil) {
        self.repositories = repositories
        self.managed = managed
        self.otherSourcesAllowed = otherSourcesAllowed
        self.signingKeys = signingKeys
    }

    public init(policy: ManagedPolicy, own: [RegistryReference]) {
        self.init(
            repositories: (policy.imageRepositories ?? own).map(\.description),
            managed: policy.imageRepositories != nil, otherSourcesAllowed: policy.allows(.allowOtherMachineSources),
            signingKeys: policy.imageSigningKeys?.map(\.id))
    }
}

// One tag of a repository, as `template list --remote` and the creator show it. A pull by `reference` takes exactly
// this push, checked against its digest.
public struct OrganizationImage: Codable, Hashable, Sendable, Identifiable {
    // `registry/repository`.
    public var repository: String
    public var tag: String
    public var digest: String
    // `registry/repository@digest`.
    public var reference: String
    public var operatingSystem: GuestOperatingSystem
    // The bytes a pull downloads.
    public var size: UInt64
    public var created: Date?
    // Who the image says pushed it.
    public var publisher: String?
    // Nil when the organization names no signing key.
    public var signature: ImageSignatureStatus?
    // The library's template pulled from this digest, if any.
    public var template: String?

    public init(
        repository: String, tag: String, digest: String, operatingSystem: GuestOperatingSystem, size: UInt64,
        created: Date? = nil, publisher: String? = nil, signature: ImageSignatureStatus? = nil, template: String? = nil
    ) {
        self.repository = repository
        self.tag = tag
        self.digest = digest
        reference = "\(repository)@\(digest)"
        self.operatingSystem = operatingSystem
        self.size = size
        self.created = created
        self.publisher = publisher
        self.signature = signature
        self.template = template
    }

    public var id: String { "\(repository):\(tag)" }

    // A pull of it is refused when the organization requires signatures and this one doesn't hold.
    public var isPullable: Bool {
        signature.map { $0.state == .verified } ?? true
    }

    // The digest as people compare it: its first 12 hex digits.
    public var shortDigest: String {
        String(digest.dropFirst("sha256:".count).prefix(12))
    }

    // The template a pull of it makes, by the repository's last part and its tag.
    public var suggestedName: String {
        let base = (try? RegistryReference(parsing: repository))?.suggestedName ?? "image"
        let tag = tag.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        let name = "\(base)-\(String(tag))".trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return (try? MachineName.validate(name)) != nil ? name : base
    }
}

// A repository that could not be listed, and why.
public struct ImageRepositoryProblem: Codable, Hashable, Sendable {
    public var repository: String
    public var problem: String

    public init(repository: String, problem: String) {
        self.repository = repository
        self.problem = problem
    }
}

// `template list --remote --json`: the images of every repository the list names, newest tag first in each.
public struct OrganizationImageListing: Codable, Hashable, Sendable {
    public var repositories: ImageRepositoryList
    public var images: [OrganizationImage]
    public var problems: [ImageRepositoryProblem]

    public init(repositories: ImageRepositoryList, images: [OrganizationImage], problems: [ImageRepositoryProblem]) {
        self.repositories = repositories
        self.images = images
        self.problems = problems
    }
}

extension ManagedPolicy {
    // Every pull needs a signature by one of the organization's keys.
    public var requiresSignatures: Bool {
        imageSigningKeys != nil
    }

    // A pull of an image outside the organization's repositories, while new machines come only from them.
    public func refusal(ofPull reference: RegistryReference) -> ManagedKey? {
        guard !allows(.allowOtherMachineSources) else { return nil }
        return ImageRepository.contains(imageRepositories ?? [], reference) ? nil : .allowOtherMachineSources
    }

    // A new machine from `source`: a creation or an import has none. While new machines come only from the
    // organization's images, the source must be a template pulled from one of its repositories, and with signing keys,
    // one whose pull verified a signature by a key it still names.
    public func refusal(ofMachineFrom source: MachineConfiguration?) -> ManagedKey? {
        guard !allows(.allowOtherMachineSources) else { return nil }
        guard let source, source.isTemplate, let pulled = source.pulledFrom, isOrganizationImage(pulled) else {
            return .allowOtherMachineSources
        }
        return nil
    }

    public func isOrganizationImage(_ pulled: PulledImage) -> Bool {
        guard let reference = try? RegistryReference(parsing: pulled.reference),
            ImageRepository.contains(imageRepositories ?? [], reference)
        else { return false }
        guard let keys = imageSigningKeys else { return true }
        return pulled.signedBy.map { signer in keys.contains { $0.id == signer } } ?? false
    }
}
