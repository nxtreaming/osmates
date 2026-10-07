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

    public init(directory: URL = ImageCache.defaultDirectory) {
        self.directory = directory
    }

    // Apple publishes no checksum for restore images; they come over HTTPS from Apple and the installer checks them.
    public func restoreImage(_ image: RestoreImage) async throws -> URL {
        if image.url.isFileURL { return image.url }
        guard image.url.scheme == "https" else { throw ImageError.insecureSource(image.url) }
        let entry = directory.appending(path: "\(RestoreImage.catalogID)-\(image.build)", directoryHint: .isDirectory)
        let file = entry.appending(path: Self.restoreImageName)
        if FileManager.default.fileExists(atPath: file.path) { return file }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let download = directory.appending(path: "\(entry.lastPathComponent).download")
        let digest = try await fetch(image.url, to: download, algorithm: .sha256)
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
        return file
    }

    static let restoreImageName = "restore.ipsw"

    public func baseImage(of image: GuestImage) async throws -> BaseImage {
        let digest: FileDigest
        do {
            digest = try await publishedDigest(of: image)
        } catch {
            // Offline, the newest image already in the cache will do.
            if let cached = cachedImages(of: image.id).first {
                Self.logger.info(
                    "Using cached \(image.id, privacy: .public): \(String(describing: error), privacy: .public)")
                return cached
            }
            throw error
        }
        let entry = directory.appending(path: "\(digest.algorithm.rawValue)-\(digest.hex)", directoryHint: .isDirectory)
        let disk = entry.appending(path: Self.diskName)
        if FileManager.default.fileExists(atPath: disk.path) {
            return BaseImage(url: disk, digest: digest)
        }

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let download = directory.appending(path: "\(entry.lastPathComponent).download")
        let actual = try await fetch(image.url, to: download, algorithm: digest.algorithm)
        guard actual == digest else {
            try? FileManager.default.removeItem(at: download)
            throw ImageError.digestMismatch(expected: digest, actual: actual)
        }

        // The entry is assembled under another name and renamed into place.
        let staging = directory.appending(path: "\(entry.lastPathComponent).unpacking", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: staging)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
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
        return BaseImage(url: disk, digest: digest)
    }

    private func publishedDigest(of image: GuestImage) async throws -> FileDigest {
        let sources = [image.url, image.checksums] + (image.signature.flatMap(\.url).map { [$0] } ?? [])
        guard sources.allSatisfy({ ["https", "file"].contains($0.scheme) }) else {
            throw ImageError.checksumUnavailable("images, checksums and signatures must come over HTTPS")
        }
        let checksums = try await Self.small(image.checksums)
        let signature = try await image.signature.flatMap(\.url).asyncMap(Self.small)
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

    private static func small(_ url: URL) async throws -> Data {
        do {
            let (body, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw ImageError.checksumUnavailable("HTTP \(http.statusCode) from \(url.absoluteString)")
            }
            return body
        } catch let error as ImageError {
            throw error
        } catch {
            throw ImageError.checksumUnavailable(error.localizedDescription)
        }
    }

    private func fetch(_ url: URL, to file: URL, algorithm: DigestAlgorithm) async throws -> FileDigest {
        var lastError: (any Error)?
        for attempt in 1...Self.attempts {
            do {
                return try await Download.fetch(url, to: file, algorithm: algorithm)
            } catch {
                lastError = error
                Self.logger.error("Download attempt \(attempt) failed: \(String(describing: error), privacy: .public)")
            }
        }
        throw lastError ?? ImageError.downloadFailed(url.absoluteString)
    }

    private func cachedImages(of id: String) -> [BaseImage] {
        let entries =
            (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return entries.compactMap { entry -> (CacheRecord, URL)? in
            guard let data = try? Data(contentsOf: entry.appending(path: Self.recordName)),
                let record = try? JSONDecoder().decode(CacheRecord.self, from: data), record.image == id
            else { return nil }
            return (record, entry.appending(path: Self.diskName))
        }
        .sorted { $0.0.downloadedAt > $1.0.downloadedAt }
        .map { BaseImage(url: $0.1, digest: $0.0.digest) }
    }

    static func unpack(_ download: URL, format: ImageFormat, to disk: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result { try unpackNow(download, format: format, to: disk) })
            }
        }
    }

    private static func unpackNow(_ download: URL, format: ImageFormat, to disk: URL) throws {
        let input = try FileHandle(forReadingFrom: download)
        defer { try? input.close() }
        let output = try SparseFileWriter(creating: disk)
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
