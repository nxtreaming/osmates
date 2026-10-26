import Foundation
import OSMatesApplication
import OSMatesDomain
import os

public actor ImageCache: ImageProvider {
    public static var defaultDirectory: URL {
        URL.cachesDirectory.appending(path: "OSMates/Images", directoryHint: .isDirectory)
    }

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "images")
    private static let attempts = 3

    public nonisolated let directory: URL
    private let configuration: URLSessionConfiguration
    // The fetch of each cache entry, which creations of one image share.
    private var fetches: [URL: SharedFetch] = [:]
    // The names of the partial files fetches write now.
    private var writing: Set<String> = []

    // `configuration` is for every request, which tests point at a stub.
    public init(directory: URL = ImageCache.defaultDirectory, configuration: URLSessionConfiguration = .ephemeral) {
        self.directory = directory
        self.configuration = configuration
    }

    public func isCached(_ image: GuestImage) async -> Bool {
        !cachedImages(of: image).isEmpty
    }

    public func isCached(_ image: RestoreImage) async -> Bool {
        FileManager.default.fileExists(atPath: restoreImageEntry(image).appending(path: Self.restoreImageName).path)
    }

    public func downloadSize(of url: URL) async -> UInt64? {
        await Download.contentLength(of: url, configuration: configuration)
    }

    // The newest partial file of the image, which its next download resumes.
    public func downloadedPart(of image: GuestImage) async -> UInt64 {
        let parts = partials(of: image.id).compactMap { part -> (size: Int, modified: Date)? in
            guard let values = try? part.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else {
                return nil
            }
            return (values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        return UInt64(parts.max { $0.modified < $1.modified }?.size ?? 0)
    }

    public func downloadedPart(of image: RestoreImage) async -> UInt64 {
        let part = partial(ofEntry: restoreImageEntry(image))
        return UInt64((try? part.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    // A partial file is named after its image, so that one of an older build or digest can be found.
    private func partial(ofEntry entry: URL, image id: String? = nil) -> URL {
        directory.appending(path: "\(id.map { "\($0)-" } ?? "")\(entry.lastPathComponent).download")
    }

    private func partials(of id: String) -> [URL] {
        let entries =
            (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return entries.filter { $0.pathExtension == "download" && $0.lastPathComponent.hasPrefix("\(id)-") }
    }

    // The image's partial files of other builds or digests, which no download resumes, except one a fetch writes.
    private func removePartials(of id: String, keeping current: URL) {
        for part in partials(of: id)
        where part.lastPathComponent != current.lastPathComponent && !writing.contains(part.lastPathComponent) {
            try? FileManager.default.removeItem(at: part)
        }
    }

    // Callers of one cache entry share its fetch (SharedFetch).
    private func shared(
        _ entry: URL, progress: @escaping ImageProgress,
        _ work: @escaping @Sendable (@escaping ImageProgress) async throws -> Void
    ) async throws {
        while true {
            if let fetch = fetches[entry] {
                if let caller = fetch.join(progress) {
                    return try await fetch.wait(caller)
                }
                // Every caller left it; it ends before a new fetch writes the same files.
                await fetch.ended()
                if fetches[entry] === fetch {
                    fetches[entry] = nil
                }
                continue
            }
            let fetch = SharedFetch()
            fetches[entry] = fetch
            guard let caller = fetch.join(progress) else { continue }
            fetch.start(work)
            Task {
                await fetch.ended()
                if self.fetches[entry] === fetch {
                    self.fetches[entry] = nil
                }
            }
            return try await fetch.wait(caller)
        }
    }

    private func restoreImageEntry(_ image: RestoreImage) -> URL {
        directory.appending(path: "\(RestoreImage.catalogID)-\(image.build)", directoryHint: .isDirectory)
    }

    // Apple publishes no checksum for restore images; they come over HTTPS from Apple and the installer checks them.
    public func restoreImage(_ image: RestoreImage, progress: @escaping ImageProgress) async throws -> URL {
        guard image.url.scheme == "https" else { throw ImageError.insecureSource(image.url) }
        let entry = restoreImageEntry(image)
        let file = entry.appending(path: Self.restoreImageName)
        if FileManager.default.fileExists(atPath: file.path) { return file }
        try await shared(entry, progress: progress) { report in
            try await self.download(image, into: entry, progress: report)
        }
        return file
    }

    private func download(_ image: RestoreImage, into entry: URL, progress: @escaping ImageProgress) async throws {
        guard !FileManager.default.fileExists(atPath: entry.appending(path: Self.restoreImageName).path) else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let download = partial(ofEntry: entry)
        writing.insert(download.lastPathComponent)
        defer { writing.remove(download.lastPathComponent) }
        removePartials(of: RestoreImage.catalogID, keeping: download)
        let digest = try await fetch(image.url, to: download, algorithm: .sha256, progress: progress)
        progress(.finishing)
        let staging = directory.appending(path: "\(entry.lastPathComponent).unpacking", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: staging)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: download, to: staging.appending(path: Self.restoreImageName))
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o444], ofItemAtPath: staging.appending(path: Self.restoreImageName).path)
            let record = CacheRecord(image: RestoreImage.catalogID, url: image.url, digest: digest, downloadedAt: .now)
            try JSONEncoder().encode(record).write(to: staging.appending(path: Self.recordName))
            try FileManager.default.moveItem(at: staging, to: entry)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    static let restoreImageName = "restore.ipsw"

    // Debian's signed InRelease file lists the Packages index's digest, and the index lists the package's.
    public func firmware(_ firmware: FirmwarePackage) async throws -> UEFIFirmware {
        let release: Data
        do {
            release = try await small(firmware.release)
        } catch {
            if let cached = cachedFirmware(firmware).first { return cached }
            throw error
        }
        let text: String
        do {
            let keys = try firmware.signingKeys.flatMap { pinned in
                try OpenPGP.signingKeys(Data(pinned.armored.utf8), primary: pinned.fingerprint)
            }
            text = try OpenPGP.verify(cleartext: String(decoding: release, as: UTF8.self), keys: keys)
        } catch let error as OpenPGPError {
            throw ImageError.signatureInvalid(error.description)
        }
        let indexPath = "\(firmware.component)/binary-all/Packages.xz"
        guard let indexDigest = DebianArchive.digest(of: indexPath, inRelease: text) else {
            throw ImageError.checksumUnavailable("InRelease does not list \(indexPath)")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let index = directory.appending(path: "debian-\(firmware.suite)-Packages.xz.download")
        defer { try? FileManager.default.removeItem(at: index) }
        let indexActual = try await fetch(firmware.dists.appending(path: indexPath), to: index, algorithm: .sha256)
        guard indexActual == indexDigest else {
            throw ImageError.digestMismatch(expected: indexDigest, actual: indexActual)
        }
        guard let package = try DebianArchive.package(named: firmware.package, in: Self.decompressedText(index)) else {
            throw ImageError.memberMissing(firmware.package)
        }

        let entry = directory.appending(path: "\(firmware.id)-\(package.version)", directoryHint: .isDirectory)
        let cached = UEFIFirmware(
            code: entry.appending(path: Self.firmwareCodeName),
            variables: entry.appending(path: Self.firmwareVariablesName),
            version: package.version)
        if FileManager.default.fileExists(atPath: cached.variables.path) { return cached }

        let deb = directory.appending(path: "\(entry.lastPathComponent).deb.download")
        defer { try? FileManager.default.removeItem(at: deb) }
        let debActual = try await fetch(firmware.mirror.appending(path: package.filename), to: deb, algorithm: .sha256)
        guard debActual == package.digest else {
            throw ImageError.digestMismatch(expected: package.digest, actual: debActual)
        }
        let staging = directory.appending(path: "\(entry.lastPathComponent).unpacking", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: staging)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try Self.extract(
                [
                    firmware.code: staging.appending(path: Self.firmwareCodeName),
                    firmware.variables: staging.appending(path: Self.firmwareVariablesName),
                ],
                fromDebian: deb)
            for name in [Self.firmwareCodeName, Self.firmwareVariablesName] {
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o444], ofItemAtPath: staging.appending(path: name).path)
            }
            let record = CacheRecord(
                image: firmware.id, url: firmware.mirror.appending(path: package.filename),
                digest: package.digest, downloadedAt: .now)
            try JSONEncoder().encode(record).write(to: staging.appending(path: Self.recordName))
            try FileManager.default.moveItem(at: staging, to: entry)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        return cached
    }

    static let firmwareCodeName = "code.fd"
    static let firmwareVariablesName = "variables.fd"

    private func cachedFirmware(_ firmware: FirmwarePackage) -> [UEFIFirmware] {
        let entries =
            (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        // Debian versions start with a digit, which tells "edk2-2025..." from "edk2-secure-boot-2025...".
        return entries.filter {
            $0.lastPathComponent.hasPrefix(firmware.id + "-")
                && $0.lastPathComponent.dropFirst(firmware.id.count + 1).first?.isNumber == true
        }
        .filter { FileManager.default.fileExists(atPath: $0.appending(path: Self.firmwareVariablesName).path) }
        .sorted { $0.lastPathComponent > $1.lastPathComponent }
        .map {
            UEFIFirmware(
                code: $0.appending(path: Self.firmwareCodeName),
                variables: $0.appending(path: Self.firmwareVariablesName),
                version: String($0.lastPathComponent.dropFirst(firmware.id.count + 1)))
        }
    }

    private static func decompressedText(_ xz: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: xz)
        defer { try? handle.close() }
        let source = try ByteSource.xz(handle)
        var text = Data()
        while let chunk = try source.read(upTo: 1 << 20) {
            text.append(chunk)
        }
        return String(decoding: text, as: UTF8.self)
    }

    // Writes the package's files at the given paths, from its data.tar.xz member.
    static func extract(_ files: [String: URL], fromDebian deb: URL) throws {
        let archive = try FileHandle(forReadingFrom: deb)
        defer { try? archive.close() }
        let (offset, size) = try DebianArchive.member(named: "data.tar.xz", in: archive)
        try archive.seek(toOffset: offset)
        var left = size
        let source = try ByteSource.xz(
            readingUpTo: { count in
                guard left > 0, let data = try archive.read(upToCount: Int(min(UInt64(count), left))), !data.isEmpty
                else { return nil }
                left -= UInt64(data.count)
                return data
            })
        var tar = TarReader(source)
        var remaining = files
        while !remaining.isEmpty, let entry = try tar.next() {
            let path = entry.name.hasPrefix("./") ? String(entry.name.dropFirst(2)) : entry.name
            guard entry.isRegularFile, let destination = remaining.removeValue(forKey: path) else { continue }
            try tar.read(entry, into: SparseFileWriter(creating: destination))
        }
        if let missing = remaining.keys.first { throw ImageError.memberMissing(missing) }
    }

    public func baseImage(of image: GuestImage, progress: @escaping ImageProgress) async throws -> BaseImage {
        let digest: FileDigest
        do {
            digest = try await publishedDigest(of: image)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Offline, the newest image already in the cache will do.
            if let cached = cachedImages(of: image).first {
                Self.logger.info(
                    "Using cached \(image.id, privacy: .public): \(String(describing: error), privacy: .public)")
                return cached
            }
            throw error
        }
        let entry = directory.appending(path: "\(digest.algorithm.rawValue)-\(digest.hex)", directoryHint: .isDirectory)
        let disk = entry.appending(path: Self.diskName)
        if !FileManager.default.fileExists(atPath: disk.path) {
            try await shared(entry, progress: progress) { report in
                try await self.download(image, digest: digest, into: entry, progress: report)
            }
        }
        return BaseImage(url: disk, digest: digest)
    }

    // The entry is assembled under another name and renamed into place.
    private func download(
        _ image: GuestImage, digest: FileDigest, into entry: URL, progress: @escaping ImageProgress
    ) async throws {
        guard !FileManager.default.fileExists(atPath: entry.appending(path: Self.diskName).path) else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let download = partial(ofEntry: entry, image: image.id)
        writing.insert(download.lastPathComponent)
        defer { writing.remove(download.lastPathComponent) }
        removePartials(of: image.id, keeping: download)
        let actual = try await fetch(image.url, to: download, algorithm: digest.algorithm, progress: progress)
        progress(.verifying)
        guard actual == digest else {
            try? FileManager.default.removeItem(at: download)
            throw ImageError.digestMismatch(expected: digest, actual: actual)
        }

        let staging = directory.appending(path: "\(entry.lastPathComponent).unpacking", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: staging)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        progress(.unpacking)
        do {
            let unpacked = staging.appending(path: Self.diskName)
            try await Self.unpack(download, format: image.format, to: unpacked)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: unpacked.path)
            let record = CacheRecord(image: image.id, url: image.url, digest: digest, downloadedAt: .now)
            try JSONEncoder().encode(record).write(to: staging.appending(path: Self.recordName))
            try FileManager.default.moveItem(at: staging, to: entry)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        try? FileManager.default.removeItem(at: download)
    }

    private func publishedDigest(of image: GuestImage) async throws -> FileDigest {
        let sources = [image.url, image.checksums] + (image.signature.flatMap(\.url).map { [$0] } ?? [])
        guard sources.allSatisfy({ ["https", "file"].contains($0.scheme) }) else {
            throw ImageError.checksumUnavailable("images, checksums and signatures must come over HTTPS")
        }
        let checksums = try await small(image.checksums)
        let signature = try await image.signature.flatMap(\.url).asyncMap(small)
        let text = try Self.verifiedChecksums(checksums, of: image, detachedSignature: signature)
        guard let digest = FileDigest.find(image.fileName, in: text, algorithm: image.digestAlgorithm) else {
            throw ImageError.checksumUnavailable("\(image.checksums.absoluteString) does not list \(image.fileName)")
        }
        return digest
    }

    static func verifiedChecksums(_ data: Data, of image: GuestImage, detachedSignature: Data?) throws -> String {
        guard let signature = image.signature else { return String(decoding: data, as: UTF8.self) }
        do {
            let keys = try image.signingKeys.flatMap { pinned in
                try OpenPGP.signingKeys(Data(pinned.armored.utf8), primary: pinned.fingerprint)
            }
            switch signature {
            case .detached:
                guard let detachedSignature else { throw OpenPGPError.malformed("a missing signature") }
                try OpenPGP.verify(detached: detachedSignature, of: data, keys: keys)
                return String(decoding: data, as: UTF8.self)
            case .cleartext:
                return try OpenPGP.verify(cleartext: String(decoding: data, as: UTF8.self), keys: keys)
            }
        } catch let error as OpenPGPError {
            throw ImageError.signatureInvalid(error.description)
        }
    }

    private func small(_ url: URL) async throws -> Data {
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (body, response) = try await session.data(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw ImageError.checksumUnavailable("HTTP \(http.statusCode) from \(url.absoluteString)")
            }
            return body
        } catch let error as ImageError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw ImageError.checksumUnavailable(error.localizedDescription)
        }
    }

    private func fetch(_ url: URL, to file: URL, algorithm: DigestAlgorithm, progress: ImageProgress? = nil)
        async throws -> FileDigest
    {
        var lastError: (any Error)?
        var report: Download.Progress?
        if let progress {
            report = { received, expected in progress(.downloading(received: received, total: expected)) }
        }
        for attempt in 1...Self.attempts {
            do {
                return try await Download.fetch(
                    url, to: file, algorithm: algorithm, configuration: configuration, progress: report)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                Self.logger.error("Download attempt \(attempt) failed: \(String(describing: error), privacy: .public)")
            }
        }
        throw lastError ?? ImageError.downloadFailed(url.absoluteString)
    }

    // Only of the file the catalog names: an entry whose file changed has none of the old file's (ADR-0015).
    private func cachedImages(of image: GuestImage) -> [BaseImage] {
        let entries =
            (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return entries.compactMap { entry -> (CacheRecord, URL)? in
            guard let data = try? Data(contentsOf: entry.appending(path: Self.recordName)),
                let record = try? JSONDecoder().decode(CacheRecord.self, from: data), record.image == image.id,
                record.url == image.url
            else { return nil }
            return (record, entry.appending(path: Self.diskName))
        }
        .sorted { $0.0.downloadedAt > $1.0.downloadedAt }
        .map { BaseImage(url: $0.1, digest: $0.0.digest) }
    }

    // A cancelled unpack stops at its next chunk.
    static func unpack(_ download: URL, format: ImageFormat, to disk: URL) async throws {
        let stop = StopSignal()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result { try unpackNow(download, format: format, to: disk, stop: stop) })
                }
            }
        } onCancel: {
            stop.raise()
        }
    }

    private static func unpackNow(_ download: URL, format: ImageFormat, to disk: URL, stop: StopSignal) throws {
        let input = try FileHandle(forReadingFrom: download)
        defer { try? input.close() }
        let output = try SparseFileWriter(creating: disk, stop: stop)
        switch format {
        case .raw:
            var offset: UInt64 = 0
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                try output.write(chunk, at: offset)
                offset += UInt64(chunk.count)
            }
            try output.finish(size: offset)
        case .tarXZ(let member):
            var archive = TarReader(try ByteSource.xz(input))
            while let entry = try archive.next() {
                if entry.isRegularFile, entry.name == member || entry.name == "./" + member {
                    try archive.read(entry, into: output)
                    return
                }
            }
            throw ImageError.memberMissing(member)
        case .qcow2:
            try QCOW2Reader(input).read(into: output)
        }
    }

    private static let diskName = "disk.img"
    private static let recordName = "image.json"
}

extension ChecksumSignature {
    var url: URL? {
        if case .detached(let url) = self { url } else { nil }
    }
}

extension Optional {
    fileprivate func asyncMap<Mapped>(_ transform: (Wrapped) async throws -> Mapped) async rethrows -> Mapped? {
        guard let value = self else { return nil }
        return try await transform(value)
    }
}

private struct CacheRecord: Codable {
    var image: String
    var url: URL
    var digest: FileDigest
    var downloadedAt: Date
}
