import Foundation
import OSMatesDomain

// An organization's images: the repositories it names, or the person's, listed with each tag's digest, publisher and
// signature, and the signature a pull checks against the organization's keys before it writes anything (ADR-0197).
extension MachineImages: OrganizationImageService {
    // The tags a repository's listing reads, and the newest it shows.
    static let tagsRead = 1000
    static let tagsShown = 30
    // A signature's referrer manifest is a few hundred bytes.
    static let largestReferrer = 64 << 10

    public func imageRepositories() async throws -> ImageRepositoryList {
        ImageRepositoryList(
            policy: try await supervisor.policy.managedPolicy(), own: await repositories?.repositories() ?? [])
    }

    public func setImageRepositories(_ list: [RegistryReference]) async throws -> ImageRepositoryList {
        let managed = try await supervisor.policy.managedPolicy()
        if managed.imageRepositories != nil {
            throw ServiceError.managed(.imageRepositories, managed)
        }
        guard let repositories else { throw ServiceError.invalidInput("This osmatesd keeps no image repositories.") }
        var checked: [RegistryReference] = []
        for repository in list {
            switch ImageRepository.parse(repository.description) {
            case .success(let parsed) where parsed == repository:
                if !checked.contains(parsed) { checked.append(parsed) }
            case .success:
                throw ServiceError.invalidInput("\(repository) is not a repository's name.")
            case .failure(let error):
                throw ServiceError.invalidInput(error.description)
            }
        }
        guard checked.count <= ImageRepository.most else {
            throw ServiceError.invalidInput(ImageRepositoryError.tooMany.description)
        }
        try await supervisor.editions.require(.sharedImages, checked.isEmpty ? .remove : .add)
        try await repositories.setRepositories(checked)
        return ImageRepositoryList(policy: managed, own: checked)
    }

    public func organizationImages(credentials: [String: RegistryCredential]) async throws
        -> OrganizationImageListing
    {
        try await supervisor.editions.require(.sharedImages, .add)
        let managed = try await supervisor.policy.managedPolicy()
        let list = ImageRepositoryList(policy: managed, own: await repositories?.repositories() ?? [])
        let pulled = Dictionary(
            try await supervisor.library.machines().compactMap { machine in
                machine.pulledFrom.map { ($0.digest, machine.name) }
            }
        ) { first, _ in first }
        let named = list.repositories.compactMap { try? RegistryReference(parsing: $0) }
        let registries = registries
        let keys = managed.imageSigningKeys
        let listed = await withTaskGroup(of: (Int, Listed).self) { group in
            for (index, repository) in named.enumerated() {
                group.addTask {
                    let registry = registries.repository(repository, credential: credentials[repository.registry])
                    do {
                        let images = try await Self.images(
                            in: repository, registry: registry, keys: keys, pulled: pulled)
                        return (index, .images(images))
                    } catch {
                        return (index, .problem(Self.problem(error, of: repository)))
                    }
                }
            }
            var results: [(Int, Listed)] = []
            for await result in group {
                results.append(result)
            }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
        var images: [OrganizationImage] = []
        var problems: [ImageRepositoryProblem] = []
        for result in listed {
            switch result {
            case .images(let found): images += found
            case .problem(let problem): problems.append(problem)
            }
        }
        return OrganizationImageListing(repositories: list, images: images, problems: problems)
    }

    private enum Listed: Sendable {
        case images([OrganizationImage])
        case problem(ImageRepositoryProblem)
    }

    private static func problem(_ error: any Error, of repository: RegistryReference) -> ImageRepositoryProblem {
        let words = (error as? ServiceError)?.explanation.problem.description ?? String(describing: error)
        return ImageRepositoryProblem(repository: repository.description, problem: words)
    }

    // The newest tags that are machine images, newest first; a signature's tag and another artifact are left out.
    static func images(
        in repository: RegistryReference, registry: any ImageRegistry, keys: [ImageSigningKey]?,
        pulled: [String: String]
    ) async throws -> [OrganizationImage] {
        let tags = try await registry.tags(limit: tagsRead).filter { !isReferrerTag($0) }
        var images: [OrganizationImage] = []
        for tag in tags.sorted(by: >).prefix(tagsShown) {
            try Task.checkCancellation()
            let shown = RegistryReference(registry: repository.registry, repository: repository.repository, tag: tag)
                .description
            let fetched = try await registry.manifest(tag, limit: MachineImageFormat.largestManifest)
            guard let manifest = try? Self.manifest(of: fetched, reference: shown),
                manifest.artifactType == MachineImageFormat.artifactType,
                manifest.config.size <= UInt64(MachineImageFormat.largestConfig)
            else { continue }
            let config = try await registry.blob(manifest.config.digest, size: manifest.config.size)
            guard let layout = try? MachineImageLayout(manifest: manifest, config: config, reference: shown) else {
                continue
            }
            var signature: ImageSignatureStatus?
            if let keys {
                signature = try await Self.signature(of: fetched.digest, in: registry, keys: keys).status
            }
            images.append(
                OrganizationImage(
                    repository: repository.description, tag: tag, digest: fetched.digest.description,
                    operatingSystem: layout.config.machine.operatingSystem, size: layout.bytes,
                    created: manifest.annotations?[MachineImageFormat.createdAnnotation].flatMap {
                        try? Date($0, strategy: .iso8601)
                    },
                    publisher: publisher(of: manifest), signature: signature,
                    template: pulled[fetched.digest.description]))
        }
        return images.sorted { ($0.created ?? .distantPast, $0.tag) > ($1.created ?? .distantPast, $1.tag) }
    }

    // The referrers tag schema's `sha256-<hex>`, and cosign's older `sha256-<hex>.sig` and `.att`.
    static func isReferrerTag(_ tag: String) -> Bool {
        guard tag.hasPrefix("sha256-") else { return false }
        let hex = tag.dropFirst("sha256-".count).prefix { $0 != "." }
        return hex.count == 64 && hex.allSatisfy(\.isHexDigit)
    }

    // MARK: - Signatures

    // A pull goes on only with a signature by a named key.
    static func requireSignature(
        of digest: OCIDigest, in registry: any ImageRegistry, keys: [ImageSigningKey], reference: String
    ) async throws -> ImageSigningKey {
        let (status, signer) = try await signature(of: digest, in: registry, keys: keys)
        switch (status.state, signer) {
        case (.verified, let signer?): return signer
        case (.unsigned, _): throw ServiceError.imageTransfer(.unsigned(reference: reference))
        default:
            throw ServiceError.imageTransfer(
                .badSignature(reference: reference, reason: status.reason ?? "no signature holds"))
        }
    }

    // The first cosign bundle among the manifest's referrers that holds a signature of it by a named key; a registry's
    // own failure throws, so a pull doesn't take a registry that can't answer for an unsigned image.
    static func signature(of digest: OCIDigest, in registry: any ImageRegistry, keys: [ImageSigningKey])
        async throws -> (status: ImageSignatureStatus, signer: ImageSigningKey?)
    {
        let referrers = try await registry.referrers(of: digest, artifactType: CosignSignature.bundleMediaType)
            .filter { $0.artifactType == nil || $0.artifactType == CosignSignature.bundleMediaType }
            .prefix(CosignSignature.mostReferrers)
        guard !referrers.isEmpty else { return (.unsigned, nil) }
        var first: ImageSignatureFailure?
        for referrer in referrers {
            do {
                let signer = try await verify(referrer, of: digest, in: registry, keys: keys)
                return (.verified(by: signer), signer)
            } catch let failure as ImageSignatureFailure {
                first = first ?? failure
            }
        }
        return (.invalid(first ?? .notByANamedKey), nil)
    }

    private static func verify(
        _ referrer: OCIDescriptor, of digest: OCIDigest, in registry: any ImageRegistry, keys: [ImageSigningKey]
    ) async throws -> ImageSigningKey {
        guard referrer.size <= UInt64(largestReferrer) else {
            throw ImageSignatureFailure.unreadable("its referrer is larger than \(largestReferrer) bytes")
        }
        let fetched = try await registry.manifest(referrer.digest.description, limit: largestReferrer)
        guard fetched.digest == referrer.digest, let manifest = try? OCIManifest.decode(fetched.data) else {
            throw ImageSignatureFailure.unreadable("its referrer is not the manifest its digest names")
        }
        let layer = try CosignSignature.bundleLayer(of: manifest, subject: digest)
        let bundle = try await registry.blob(layer.digest, size: layer.size)
        guard OCIDigest.of(bundle) == layer.digest else {
            throw ImageSignatureFailure.unreadable("its bundle is not the one its digest names")
        }
        return try CosignSignature.verify(bundle, of: digest, with: keys)
    }
}
