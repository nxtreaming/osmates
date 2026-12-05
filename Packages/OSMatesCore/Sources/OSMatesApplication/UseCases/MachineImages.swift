import Foundation
import OSMatesDomain

// Templates through OCI registries: a push sends a template's files as chunks the registry lacks, then its manifest; a
// pull checks the manifest and config whole, writes each chunk once its digest matches, and the template joins the
// library only once every chunk is in. A pull that stops keeps what it wrote for the next pull of the same manifest
// (ADR-0186).
public struct MachineImages: Sendable {
    let supervisor: VirtualMachineSupervisor
    private let files: any MachineImageFiles
    let registries: any ImageRegistries
    // The person's repositories for listing; the organization's key wins over them (ADR-0197).
    let repositories: (any ImageRepositorySettings)?
    private let now: @Sendable () -> Date
    // The size of the ranges a push sends; a pull takes the one its image's config gives.
    private let chunkSize: UInt64

    public init(
        supervisor: VirtualMachineSupervisor, files: any MachineImageFiles, registries: any ImageRegistries,
        repositories: (any ImageRepositorySettings)? = nil, now: @escaping @Sendable () -> Date = { .now },
        chunkSize: UInt64 = MachineImageFormat.chunkSize
    ) {
        self.supervisor = supervisor
        self.files = files
        self.registries = registries
        self.repositories = repositories
        self.now = now
        self.chunkSize = chunkSize
    }

    // What a manifest holds besides its layers, with room to spare.
    static let manifestOverhead = 1024

    // Pushing needs the edition; pulling never does (ADR-0164).
    public func push(_ request: ImagePushRequest, job: JobID, progress: @escaping FileTransfers.Progress)
        async throws -> ImagePushResult
    {
        try await supervisor.editions.require(.templatePush, .add)
        let clock = ContinuousClock()
        let started = clock.now
        let files = files
        let (template, opened) = try await supervisor.openTemplate(named: request.template) { machine in
            try await files.open(machine.id, job: job)
        }
        let reference = try Self.checked(request.reference).tagged
        let registry = registries.repository(reference, credential: request.credential)
        let total = opened.files.reduce(UInt64(0)) { $0 + $1.size }
        await progress(JobProgress(fraction: 0, message: ImagePushResult.progress(0, of: total)))
        var chunks: [MachineImageChunk] = []
        var manifestBytes = Self.manifestOverhead
        var uploaded = 0
        var uploadedBytes: UInt64 = 0
        var done: UInt64 = 0
        let encoder = JSONEncoder.sorted()
        for file in opened.files {
            for range in MachineImageFormat.ranges(ofSize: file.size, chunkSize: chunkSize) {
                try Task.checkCancellation()
                if let data = try await opened.read(file.path, at: range.offset, length: range.length) {
                    let chunk = MachineImageChunk(
                        path: file.path, offset: range.offset, length: range.length, digest: OCIDigest.of(data))
                    manifestBytes += try encoder.encode(chunk.descriptor).count + 1
                    guard manifestBytes <= MachineImageFormat.largestManifest else {
                        throw ServiceError.imageTransfer(.tooLarge(template: template.name, bytes: total))
                    }
                    if try await !registry.hasBlob(chunk.digest) {
                        try await registry.upload(data, digest: chunk.digest)
                        uploaded += 1
                        uploadedBytes += range.length
                    }
                    chunks.append(chunk)
                }
                done += range.length
                await progress(
                    JobProgress(
                        fraction: total == 0 ? 1 : Double(done) / Double(total),
                        message: ImagePushResult.progress(done, of: total)))
            }
        }
        let layout = MachineImageLayout(
            config: MachineImageConfig(machine: template.forImage(), files: opened.files, chunkSize: chunkSize),
            chunks: chunks)
        let config = try layout.config.encoded()
        let configDigest = OCIDigest.of(config)
        if try await !registry.hasBlob(configDigest) {
            try await registry.upload(config, digest: configDigest)
        }
        // The template's own date, so that pushing it again gives the same manifest.
        let manifest = try layout.manifest(
            config: OCIDescriptor(
                mediaType: MachineImageFormat.configMediaType, digest: configDigest, size: UInt64(config.count)),
            created: template.templateSince ?? template.createdAt,
            publisher: request.publisher.flatMap(ImagePushRequest.checkedPublisher)
        ).encoded()
        guard manifest.count <= MachineImageFormat.largestManifest else {
            throw ServiceError.imageTransfer(.tooLarge(template: template.name, bytes: total))
        }
        try await registry.putManifest(
            manifest, mediaType: OCIMediaType.imageManifest, tag: reference.tag ?? RegistryReference.defaultTag)
        return ImagePushResult(
            template: template.name, reference: reference.description, digest: OCIDigest.of(manifest).description,
            chunks: chunks.count, uploadedChunks: uploaded, uploadedBytes: uploadedBytes, size: layout.bytes,
            elapsed: Milliseconds(clock.now - started))
    }

    public func pull(_ request: ImagePullRequest, progress: @escaping FileTransfers.Progress)
        async throws -> ImagePullResult
    {
        let clock = ContinuousClock()
        let started = clock.now
        let reference = try Self.checked(request.reference)
        let shown = reference.description
        // The organization's keys apply in every edition, before anything is asked of the registry (ADR-0197).
        let managed = try await supervisor.policy.managedPolicy()
        if let key = managed.refusal(ofPull: reference) {
            throw ServiceError.managed(key, managed)
        }
        await progress(JobProgress(message: "Reading \(host: shown)"))
        let registry = registries.repository(reference, credential: request.credential)
        let fetched = try await registry.manifest(
            reference.manifestReference, limit: MachineImageFormat.largestManifest)
        if let pinned = reference.digest, fetched.digest != pinned {
            throw ServiceError.imageTransfer(.digestMismatch(reference: shown, digest: pinned.description))
        }
        let manifest = try Self.manifest(of: fetched, reference: shown)
        // The signature names the manifest's digest, which names every chunk's, so nothing is written before it holds.
        var signer: ImageSigningKey?
        if let keys = managed.imageSigningKeys {
            await progress(JobProgress(message: "Checking \(host: shown)'s signature"))
            signer = try await Self.requireSignature(of: fetched.digest, in: registry, keys: keys, reference: shown)
        }
        guard manifest.config.size <= UInt64(MachineImageFormat.largestConfig) else {
            throw ServiceError.imageTransfer(.notAMachineImage(reference: shown, reason: "its config is too large"))
        }
        let config = try await registry.blob(manifest.config.digest, size: manifest.config.size)
        let layout: MachineImageLayout
        do {
            layout = try MachineImageLayout(manifest: manifest, config: config, reference: shown)
        } catch {
            throw ServiceError.imageTransfer(error)
        }
        guard let name = request.name ?? reference.suggestedName else {
            throw ServiceError.invalidInput("\(reference.repository) gives no machine name: name the template.")
        }
        let library = supervisor.library
        // Held until the image is in, so that no machine takes either name meanwhile (ADR-0235).
        let names = try await library.reserveNames(name, system: layout.config.machine.operatingSystem)
        let template = layout.config.machine.pulledTemplate(
            named: names, from: reference, digest: fetched.digest, at: now(), signedBy: signer,
            publisher: Self.publisher(of: manifest))
        do {
            try template.validate()
            try supervisor.library.checkLimits(of: template)
        } catch let error as ServiceError {
            await library.releaseNames(names)
            throw error
        } catch {
            await library.releaseNames(names)
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        do {
            let result = try await receive(
                layout, as: template, digest: fetched.digest, reference: shown, from: registry, progress: progress)
            await library.releaseNames(names)
            return ImagePullResult(
                template: MachineDetails(template), reference: shown, digest: fetched.digest.description,
                chunks: layout.chunks.count, downloadedChunks: result.chunks, downloadedBytes: result.bytes,
                elapsed: Milliseconds(clock.now - started))
        } catch {
            await library.releaseNames(names)
            throw error
        }
    }

    // A chunk an earlier pull wrote is read back before it counts.
    private func receive(
        _ layout: MachineImageLayout, as template: MachineConfiguration, digest: OCIDigest, reference: String,
        from registry: any ImageRegistry, progress: @escaping FileTransfers.Progress
    ) async throws -> (chunks: Int, bytes: UInt64) {
        let pull = try await files.beginPull(digest, files: layout.config.files)
        let total = layout.bytes
        let written = layout.chunks.filter(pull.written.contains).reduce(UInt64(0)) { $0 + $1.length }
        try await supervisor.library.checkRoomForPull(total - written)
        var done: UInt64 = 0
        var chunks = 0
        var bytes: UInt64 = 0
        await progress(JobProgress(fraction: 0, message: ImagePullResult.progress(0, of: total)))
        for chunk in layout.chunks {
            try Task.checkCancellation()
            if pull.written.contains(chunk), try await files.holds(chunk, in: pull) {
                done += chunk.length
                continue
            }
            let data = try await registry.blob(chunk.digest, size: chunk.length)
            guard OCIDigest.of(data) == chunk.digest else {
                throw ServiceError.imageTransfer(
                    .digestMismatch(reference: reference, digest: chunk.digest.description))
            }
            do {
                try await files.write(data, as: chunk, in: pull)
            } catch let filled as VolumeFilled {
                throw ServiceError.volumeFilled(volume: filled.volume, purpose: .creation, creation: nil, file: nil)
            }
            chunks += 1
            bytes += chunk.length
            done += chunk.length
            await progress(
                JobProgress(
                    fraction: total == 0 ? 1 : Double(done) / Double(total),
                    message: ImagePullResult.progress(done, of: total)))
        }
        let files = files
        try await supervisor.joinPulledTemplate(template) { try await files.commit(pull, as: template) }
        return (chunks, bytes)
    }

    // A request's name is read again as the grammar reads it, whatever client sent it.
    private static func checked(_ reference: RegistryReference) throws -> RegistryReference {
        guard (try? RegistryReference(parsing: reference.description)) == reference else {
            throw ServiceError.invalidInput("\(reference) is not an image's name.")
        }
        return reference
    }

    // Who the image says pushed it: a registry's words, kept to one short line.
    static func publisher(of manifest: OCIManifest) -> String? {
        manifest.annotations?[MachineImageFormat.authorsAnnotation].flatMap(ImagePushRequest.checkedPublisher)
    }

    // An index lists images for several platforms, which no machine is.
    static func manifest(of fetched: FetchedManifest, reference: String) throws -> OCIManifest {
        let type = fetched.mediaType?.split(separator: ";").first.map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        if let type, [OCIMediaType.imageIndex, OCIMediaType.dockerManifestList].contains(type) {
            throw ServiceError.imageTransfer(
                .notAMachineImage(reference: reference, reason: "it is an index of images for several platforms"))
        }
        if let type, type != OCIMediaType.imageManifest {
            throw ServiceError.imageTransfer(
                .notAMachineImage(reference: reference, reason: "its manifest is \(type), not an OCI image manifest"))
        }
        do {
            return try OCIManifest.decode(fetched.data)
        } catch {
            throw ServiceError.imageTransfer(
                .notAMachineImage(reference: reference, reason: "its manifest cannot be read"))
        }
    }
}
