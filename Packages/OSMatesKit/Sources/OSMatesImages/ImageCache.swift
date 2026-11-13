import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import os

public actor ImageCache: ImageProvider {
    public static var defaultDirectory: URL {
        URL.cachesDirectory.appending(path: "OSMates/Images", directoryHint: .isDirectory)
    }

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "images")
    private static let attempts = 3

    // Where the cache is now: the folder `locate` gave at the last use that began while nothing else used the cache
    // (ADR-0068).
    public nonisolated var directory: URL {
        place.withLock { $0 }
    }

    private let place: Mutex<URL>
    private let locate: @Sendable () -> URL
    // Uses that run now, and whether a move holds the cache.
    private var uses = 0
    private var held = false
    private let configuration: URLSessionConfiguration
    private let unpacker: ImageUnpacker
    // Runs as the unpacker does: osmatesd's child, or in the process for a test.
    private let windowsMediaReader: WindowsMediaReader
    // The fetch of each cache entry, which creations of one image share.
    private var fetches: [URL: SharedFetch] = [:]
    // The names of the partial files fetches write now.
    private var writing: Set<String> = []

    // `configuration` is for every request, which tests point at a stub.
    public init(
        directory: URL = ImageCache.defaultDirectory, configuration: URLSessionConfiguration = .ephemeral,
        unpacker: ImageUnpacker
    ) {
        self.init(folder: { directory }, configuration: configuration, unpacker: unpacker)
    }

    // `folder` says where the cache is at each use that begins while nothing else uses it.
    public init(
        folder: @escaping @Sendable () -> URL, configuration: URLSessionConfiguration = .ephemeral,
        unpacker: ImageUnpacker
    ) {
        locate = folder
        place = Mutex(folder())
        self.configuration = configuration
        self.unpacker = unpacker
        windowsMediaReader = WindowsMediaReader(unpacker)
    }

    // MARK: - Uses and moves (ADR-0068)

    public func beginMove() async throws {
        guard uses == 0, fetches.isEmpty, writing.isEmpty else { throw ServiceError.imageCacheRefused(.downloading) }
        held = true
    }

    public func endMove() async {
        held = false
    }

    // Every path of one use leads into one folder: the folder is found again only while nothing else uses the cache.
    private func relocate() {
        guard !held, uses == 0, fetches.isEmpty, writing.isEmpty else { return }
        let folder = locate()
        place.withLock { $0 = folder }
    }

    private func using<Result: Sendable>(_ work: () async throws -> Result) async throws -> Result {
        if held { throw ServiceError.imageCacheRefused(.moving) }
        relocate()
        uses += 1
        defer { uses -= 1 }
        return try await work()
    }

    public func isCached(_ image: GuestImage) async -> Bool {
        relocate()
        return !cachedImages(of: image).isEmpty
    }

    public func isCached(_ image: RestoreImage) async -> Bool {
        relocate()
        return FileManager.default.fileExists(
            atPath: restoreImageEntry(image).appending(path: Self.restoreImageName).path)
    }

    public func downloadSize(of url: URL) async -> UInt64? {
        await Download.contentLength(of: url, configuration: configuration)
    }

    // The newest partial file of the image, which its next download resumes.
    public func downloadedPart(of image: GuestImage) async -> UInt64 {
        relocate()
        let parts = partials(of: image.id).compactMap { part -> (size: Int, modified: Date)? in
            guard let values = try? part.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else {
                return nil
            }
            return (values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }
        return UInt64(parts.max { $0.modified < $1.modified }?.size ?? 0)
    }

    public func downloadedPart(of image: RestoreImage) async -> UInt64 {
        relocate()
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
        try await using { try await sharedRestoreImage(image, progress: progress) }
    }

    private func sharedRestoreImage(_ image: RestoreImage, progress: @escaping ImageProgress) async throws -> URL {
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
            let record = CacheRecord(
                image: RestoreImage.catalogID, url: image.url, name: Self.restoreImageName, digest: digest,
                downloadedAt: .now)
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
        try await using { try await verifiedFirmware(firmware) }
    }

    private func verifiedFirmware(_ firmware: FirmwarePackage) async throws -> UEFIFirmware {
        let release: Data
        do {
            release = try await small(firmware.release)
        } catch {
            if let cached = cachedFirmwares(firmware).first { return cached }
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
                image: firmware.id, url: firmware.mirror.appending(path: package.filename), name: package.filename,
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

    // The newest the cache holds, from a listing of its folder, which a new machine gets offline (ADR-0124).
    public func cachedFirmware(_ firmware: FirmwarePackage) -> UEFIFirmware? {
        cachedFirmwares(firmware).first
    }

    private func cachedFirmwares(_ firmware: FirmwarePackage) -> [UEFIFirmware] {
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

    public func baseImage(of image: GuestImage, limit: UInt64, progress: @escaping ImageProgress) async throws
        -> BaseImage
    {
        try await using {
            do {
                return try await catalogImage(image, limit: limit, progress: progress)
            } catch let error as ImageError {
                throw serviceError(error)
            }
        }
    }

    private func catalogImage(_ image: GuestImage, limit: UInt64, progress: @escaping ImageProgress) async throws
        -> BaseImage
    {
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
        let entry = self.entry(digest)
        if let cached = cachedImage(at: entry) { return cached }
        try await shared(entry, progress: progress) { report in
            try await self.download(image, digest: digest, into: entry, limit: limit, progress: report)
        }
        return try existing(entry)
    }

    // The entry is assembled under another name and renamed into place.
    private func download(
        _ image: GuestImage, digest: FileDigest, into entry: URL, limit: UInt64, progress: @escaping ImageProgress
    ) async throws {
        guard cachedImage(at: entry) == nil else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let download = partial(ofEntry: entry, image: image.id)
        writing.insert(download.lastPathComponent)
        defer { writing.remove(download.lastPathComponent) }
        removePartials(of: image.id, keeping: download)
        let kept = Self.size(of: download)
        let actual = try await fetch(
            image.url, to: download, algorithm: digest.algorithm, limit: limit, progress: progress)
        progress(.verifying)
        guard actual == digest else {
            try? FileManager.default.removeItem(at: download)
            throw ImageError.digestMismatch(expected: digest, actual: actual)
        }
        let record = CacheRecord(
            image: image.id, url: image.url, name: image.fileName, digest: digest, downloadedAt: .now)
        if image.isInstaller {
            return try keep(download, record: record, into: entry)
        }
        try await unpack(
            download, format: image.format, record: record, into: entry,
            limit: Self.left(of: limit, after: download, kept: kept), progress: progress)
        try? FileManager.default.removeItem(at: download)
    }

    // An installer's ISO is the entry's disk as downloaded, never unpacked (ADR-0156).
    private func keep(_ download: URL, record: CacheRecord, into entry: URL) throws {
        let staging = directory.appending(path: "\(entry.lastPathComponent).unpacking", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: staging)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            let disk = staging.appending(path: Self.diskName)
            try FileManager.default.moveItem(at: download, to: disk)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: disk.path)
            var record = record
            record.format = .raw
            record.virtualSize = Self.size(of: disk)
            try JSONEncoder().encode(record).write(to: staging.appending(path: Self.recordName))
            try? FileManager.default.removeItem(at: entry)
            try FileManager.default.moveItem(at: staging, to: entry)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    private static func size(of file: URL) -> UInt64 {
        UInt64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    // The room was measured with the partial file kept; the download stays on the volume until the unpack ends.
    private static func left(of limit: UInt64, after download: URL, kept: UInt64) -> UInt64 {
        let written = size(of: download) - min(size(of: download), kept)
        return limit - min(limit, written)
    }

    // The unpacker writes the disk into a staging folder, which becomes the entry with its record.
    private func unpack(
        _ file: URL, format: ImageFormat?, record: CacheRecord, into entry: URL, limit: UInt64,
        progress: @escaping ImageProgress
    ) async throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try await unpack(handle, format: format, record: record, into: entry, limit: limit, progress: progress)
    }

    private func unpack(
        _ handle: FileHandle, format: ImageFormat?, record: CacheRecord, into entry: URL, limit: UInt64,
        progress: @escaping ImageProgress
    ) async throws {
        let staging = directory.appending(path: "\(entry.lastPathComponent).unpacking", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: staging)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        progress(.unpacking)
        do {
            let info = try await unpacker.run(
                handle, into: staging, options: ImageUnpacker.Options(format: format, limit: limit, check: false))
            let unpacked = staging.appending(path: Self.diskName)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: unpacked.path)
            var record = record
            record.format = info.format
            record.virtualSize = info.virtualSize
            record.bootLoader = info.bootLoader
            record.loaderSigners = info.loaderSigners
            try JSONEncoder().encode(record).write(to: staging.appending(path: Self.recordName))
            // An entry without a whole record is no entry.
            try? FileManager.default.removeItem(at: entry)
            try FileManager.default.moveItem(at: staging, to: entry)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    private func entry(_ digest: FileDigest) -> URL {
        directory.appending(path: "\(digest.algorithm.rawValue)-\(digest.hex)", directoryHint: .isDirectory)
    }

    private func cachedImage(at entry: URL) -> BaseImage? {
        let disk = entry.appending(path: Self.diskName)
        guard let data = try? Data(contentsOf: entry.appending(path: Self.recordName)),
            let record = try? JSONDecoder().decode(CacheRecord.self, from: data),
            let format = record.format, let virtualSize = record.virtualSize,
            FileManager.default.fileExists(atPath: disk.path)
        else { return nil }
        return BaseImage(
            url: disk, digest: record.digest,
            info: DiskImageInfo(
                format: format, virtualSize: virtualSize, bootLoader: record.bootLoader,
                loaderSigners: record.loaderSigners))
    }

    private func existing(_ entry: URL) throws -> BaseImage {
        guard let image = cachedImage(at: entry) else {
            throw ImageError.unpackerFailed("the cache entry \(entry.lastPathComponent) is incomplete")
        }
        return image
    }

    // MARK: - Disk images by file or URL (ADR-0090)

    public func isCached(_ digest: FileDigest) async -> Bool {
        relocate()
        return cachedImage(at: entry(digest)) != nil
    }

    public func downloadedPart(of digest: FileDigest) async -> UInt64 {
        relocate()
        return UInt64((try? urlPartial(digest).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    // Named by digest, never by an image id, so that no catalog download removes it.
    private func urlPartial(_ digest: FileDigest) -> URL {
        directory.appending(path: "url-\(digest.algorithm.rawValue)-\(digest.hex).download")
    }

    public func removePartial(_ digest: FileDigest) async {
        // A move takes the partial file along, which the creation's next attempt resumes there.
        guard !held else { return }
        relocate()
        let entry = entry(digest)
        if let fetch = fetches[entry] {
            // Another creation still waits on the fetch that writes it.
            guard fetch.isAbandoned else { return }
            await fetch.ended()
        }
        let partial = urlPartial(digest)
        guard !writing.contains(partial.lastPathComponent) else { return }
        try? FileManager.default.removeItem(at: partial)
    }

    public func diskImage(
        _ source: DiskImageSource, file: HandedFile?, digest: FileDigest?, limit: UInt64,
        progress: @escaping ImageProgress
    ) async throws -> BaseImage {
        try await using {
            try await diskImageEntry(source, file: file, digest: digest, limit: limit, progress: progress)
        }
    }

    private func diskImageEntry(
        _ source: DiskImageSource, file: HandedFile?, digest: FileDigest?, limit: UInt64,
        progress: @escaping ImageProgress
    ) async throws -> BaseImage {
        do {
            switch source {
            case .download(let url, _):
                guard url.scheme?.lowercased() == "https" else { throw ImageError.insecureSource(url) }
                guard let digest else { throw ImageError.checksumRequired(offered: nil) }
                let entry = entry(digest)
                if let cached = cachedImage(at: entry) { return cached }
                try await shared(entry, progress: progress) { report in
                    try await self.download(url, digest: digest, into: entry, limit: limit, progress: report)
                }
                return try existing(entry)
            case .file(let name):
                if let digest, let cached = cachedImage(at: entry(digest)) { return cached }
                guard let file else { throw DiskImageFileNeeded(file: name) }
                return try await handed(file, limit: limit, progress: progress)
            }
        } catch let error as ImageError {
            throw serviceError(error)
        }
    }

    private func download(
        _ url: URL, digest: FileDigest, into entry: URL, limit: UInt64, progress: @escaping ImageProgress
    ) async throws {
        guard cachedImage(at: entry) == nil else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let download = urlPartial(digest)
        writing.insert(download.lastPathComponent)
        defer { writing.remove(download.lastPathComponent) }
        let kept = Self.size(of: download)
        let actual = try await fetch(url, to: download, algorithm: digest.algorithm, limit: limit, progress: progress)
        progress(.verifying)
        guard actual == digest else {
            try? FileManager.default.removeItem(at: download)
            throw ImageError.digestMismatch(expected: digest, actual: actual)
        }
        let shown = ImageURL.withoutQuery(url)
        let record = CacheRecord(
            image: MachineTemplate.linuxImage.id, url: shown, name: shown.lastPathComponent, digest: digest,
            downloadedAt: .now)
        try await unpack(
            download, format: nil, record: record, into: entry,
            limit: Self.left(of: limit, after: download, kept: kept), progress: progress)
        try? FileManager.default.removeItem(at: download)
    }

    // Read through its descriptor only: hashed, then unpacked from it, and refused if it changed between.
    private func handed(_ file: HandedFile, limit: UInt64, progress: @escaping ImageProgress) async throws
        -> BaseImage
    {
        let before = try FileIdentity(file.handle.fileDescriptor)
        progress(.verifying)
        let digest = try await Self.sha256(file.handle, size: before.size)
        let entry = entry(digest)
        if let cached = cachedImage(at: entry) { return cached }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await shared(entry, progress: progress) { report in
            guard await self.cachedImage(at: entry) == nil else { return }
            let record = CacheRecord(
                image: MachineTemplate.linuxImage.id, url: nil, name: file.name, digest: digest, downloadedAt: .now)
            try await self.unpack(
                file.handle, format: nil, record: record, into: entry, limit: limit, progress: report)
            guard try FileIdentity(file.handle.fileDescriptor) == before else {
                try? FileManager.default.removeItem(at: entry)
                throw ImageError.fileChanged(file.name)
            }
        }
        return try existing(entry)
    }

    // SHA-256 through pread, off the actor, stopping at a cancel.
    private static func sha256(_ handle: FileHandle, size: UInt64) async throws -> FileDigest {
        let stop = StopSignal()
        let box = HandleBox(handle)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<FileDigest, any Error>) in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(
                        with: Result {
                            let input = try ImageInput(box.handle)
                            var hasher = StreamingHasher(.sha256)
                            var offset: UInt64 = 0
                            while offset < size {
                                if stop.isRaised { throw CancellationError() }
                                let chunk = try input.read(at: offset, count: 4 << 20)
                                guard !chunk.isEmpty else { throw ImageError.fileChanged("the file") }
                                hasher.update(chunk)
                                offset += UInt64(chunk.count)
                            }
                            return hasher.finalize()
                        })
                }
            }
        } onCancel: {
            stop.raise()
        }
    }

    public func inspect(_ file: HandedFile) async throws -> DiskImageInfo {
        try await using { try await inspected(file) }
    }

    private func inspected(_ file: HandedFile) async throws -> DiskImageInfo {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let folder = directory.appending(path: "inspect-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            return try await unpacker.run(
                file.handle, into: folder, options: ImageUnpacker.Options(format: nil, limit: .max, check: true))
        } catch let error as ImageError {
            throw serviceError(error)
        }
    }

    // An ISO boots as a RAW disk: a hybrid one's partition table names the FAT volume with its loader.
    public func installerDisc(of file: HandedFile) async throws -> DiskImageInfo {
        try await using {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let folder = directory.appending(path: "inspect-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            do {
                return try await unpacker.run(
                    file.handle, into: folder, options: ImageUnpacker.Options(format: .iso, limit: .max, check: true))
            } catch let error as ImageError {
                throw serviceError(error)
            }
        }
    }

    public func windowsMedia(of file: HandedFile) async throws -> WindowsMediaReading {
        do {
            return try await windowsMediaReader.read(file.handle)
        } catch let error as ImageError {
            throw serviceError(error)
        }
    }

    public func resolveDigest(_ checksum: ImageChecksum, image: URL) async throws -> FileDigest {
        try await using { try await resolvedDigest(checksum, image: image) }
    }

    private func resolvedDigest(_ checksum: ImageChecksum, image: URL) async throws -> FileDigest {
        switch checksum {
        case .digest(let digest):
            return digest
        case .list(let list):
            do {
                let (data, _) = try await Download.small(list, configuration: configuration)
                guard
                    let digest = ImageChecksum.digest(of: image, in: String(decoding: data, as: UTF8.self), list: list)
                else {
                    throw ImageError.checksumUnavailable(
                        "\(ImageURL.shown(list)) does not list \(ImageURL.withoutQuery(image).lastPathComponent)")
                }
                return digest
            } catch let error as ImageError {
                switch error {
                case .unanswered:
                    // Offline, the newest entry made from the same URL will do.
                    if let cached = cachedEntries(from: image).first { return cached.digest }
                    throw serviceError(.checksumUnavailable(error.description))
                case .httpStatus:
                    throw serviceError(.checksumUnavailable(error.description))
                default:
                    throw serviceError(error)
                }
            }
        }
    }

    public func offeredChecksum(for url: URL) async -> URL? {
        for candidate in ImageChecksum.candidates(beside: url) {
            guard let (data, _) = try? await Download.small(candidate, configuration: configuration) else { continue }
            if ImageChecksum.digest(of: url, in: String(decoding: data, as: UTF8.self), list: candidate) != nil {
                return candidate
            }
        }
        return nil
    }

    // Entries made from `url`, newest first, compared without query.
    private func cachedEntries(from url: URL) -> [BaseImage] {
        let shown = ImageURL.withoutQuery(url)
        let entries =
            (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return entries.compactMap { entry -> (CacheRecord, BaseImage)? in
            guard let data = try? Data(contentsOf: entry.appending(path: Self.recordName)),
                let record = try? JSONDecoder().decode(CacheRecord.self, from: data), record.url == shown,
                let image = cachedImage(at: entry)
            else { return nil }
            return (record, image)
        }
        .sorted { $0.0.downloadedAt > $1.0.downloadedAt }
        .map(\.1)
    }

    // What osmatesd's clients see of the cache's refusals.
    private func serviceError(_ error: ImageError) -> any Error {
        switch error {
        case .unsupportedImage(let problem):
            return ServiceError.unsupportedImage(problem)
        case .checksumRequired(let offered):
            return ServiceError.imageChecksumRequired(offered: offered)
        case .fileChanged(let name):
            return ServiceError.imageChanged(name)
        case .roomExceeded(let needed, let available):
            let volume = try? directory.deletingLastPathComponent().resourceValues(forKeys: [.volumeLocalizedNameKey])
            return ServiceError.insufficientSpace(
                needed: needed, available: available, volume: volume?.volumeLocalizedName ?? directory.path,
                purpose: .creation)
        default:
            return error
        }
    }

    private func publishedDigest(of image: GuestImage) async throws -> FileDigest {
        let sources = [image.url] + [image.checksums, image.signature.flatMap(\.url)].compactMap(\.self)
        guard sources.allSatisfy({ ["https", "file"].contains($0.scheme) }) else {
            throw ImageError.checksumUnavailable("images, checksums and signatures must come over HTTPS")
        }
        if let pinned = image.digest { return pinned }
        guard let list = image.checksums else {
            throw ImageError.checksumUnavailable("the catalog names no checksum for \(image.fileName)")
        }
        let checksums = try await small(list)
        let signature = try await image.signature.flatMap(\.url).asyncMap(small)
        let text = try Self.verifiedChecksums(checksums, of: image, detachedSignature: signature)
        guard let digest = FileDigest.find(image.fileName, in: text, algorithm: image.digestAlgorithm) else {
            throw ImageError.checksumUnavailable("\(list.absoluteString) does not list \(image.fileName)")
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
        do {
            return try await Download.small(url, configuration: configuration).0
        } catch let error as ImageError {
            switch error {
            case .unanswered, .httpStatus: throw ImageError.checksumUnavailable(error.description)
            default: throw error
            }
        }
    }

    private func fetch(
        _ url: URL, to file: URL, algorithm: DigestAlgorithm, limit: UInt64? = nil, progress: ImageProgress? = nil
    ) async throws -> FileDigest {
        var lastError: (any Error)?
        var report: Download.Progress?
        if let progress {
            report = { received, expected in progress(.downloading(received: received, total: expected)) }
        }
        for attempt in 1...Self.attempts {
            do {
                return try await Download.fetch(
                    url, to: file, algorithm: algorithm, limit: limit, configuration: configuration, progress: report)
            } catch is CancellationError {
                throw CancellationError()
            } catch let filled as VolumeFilled {
                // Another attempt fills it again; the creation resumes once there is room (ADR-0104).
                throw filled
            } catch let error as ImageError {
                // No other attempt passes a limit, a redirect or a server's size.
                switch error {
                case .roomExceeded, .insecureSource: throw error
                default:
                    lastError = error
                    Self.logger.error(
                        "Download attempt \(attempt) failed: \(String(describing: error), privacy: .public)")
                }
            } catch {
                lastError = error
                Self.logger.error("Download attempt \(attempt) failed: \(String(describing: error), privacy: .public)")
            }
        }
        throw lastError ?? ImageError.downloadFailed(url.absoluteString)
    }

    // Only of the file the catalog names: an entry whose file changed has none of the old file's (ADR-0015). A disk
    // image's record names `linux`, so none is ever offered for a catalog id.
    private func cachedImages(of image: GuestImage) -> [BaseImage] {
        let entries =
            (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return entries.compactMap { entry -> (CacheRecord, BaseImage)? in
            guard let data = try? Data(contentsOf: entry.appending(path: Self.recordName)),
                let record = try? JSONDecoder().decode(CacheRecord.self, from: data), record.image == image.id,
                record.url == image.url, let cached = cachedImage(at: entry)
            else { return nil }
            return (record, cached)
        }
        .sorted { $0.0.downloadedAt > $1.0.downloadedAt }
        .map(\.1)
    }

    private static let diskName = ImageUnpacker.diskName
    private static let recordName = ImageCacheLayout.recordName
}

// What identifies the handed file's content: a change between the hash and the unpack is refused (ADR-0090).
private struct FileIdentity: Equatable {
    var device: Int32
    var inode: UInt64
    var size: UInt64
    var modified: timespec

    init(_ descriptor: Int32) throws {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw ImageError.unpackerFailed("the file cannot be read: \(String(cString: strerror(errno)))")
        }
        device = status.st_dev
        inode = status.st_ino
        size = UInt64(max(status.st_size, 0))
        modified = status.st_mtimespec
    }

    static func == (lhs: FileIdentity, rhs: FileIdentity) -> Bool {
        lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.size == rhs.size
            && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
    }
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

// A disk image's entry records its URL without query, or nil for a handed file, its file's name, and what the unpacker
// found (ADR-0090).
private struct CacheRecord: Codable {
    var image: String
    var url: URL?
    var name: String?
    var digest: FileDigest
    var downloadedAt: Date
    var format: DiskImageFormat?
    var virtualSize: UInt64?
    var bootLoader: String?
    var loaderSigners: [String]?
}
