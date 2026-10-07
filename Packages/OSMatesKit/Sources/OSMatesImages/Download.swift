import CryptoKit
import Foundation
import OSMatesDomain

/// Downloads a file to disk while hashing it. A partial file from an earlier attempt is resumed with an HTTP range
/// request when the server allows it.
final class Download: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    // Unchecked: the state below is touched only on `queue`, the session's serial delegate queue, and in `start`
    // before the task runs.
    private let queue: OperationQueue
    private let destination: URL
    private var handle: FileHandle?
    private var hasher: StreamingHasher
    private var resumedFrom: UInt64 = 0
    private var failure: (any Error)?
    private var continuation: CheckedContinuation<FileDigest, any Error>?

    private init(destination: URL, algorithm: DigestAlgorithm) {
        queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        self.destination = destination
        hasher = StreamingHasher(algorithm)
    }

    /// Downloads `url` to `destination` and returns the digest of the whole file.
    static func fetch(_ url: URL, to destination: URL, algorithm: DigestAlgorithm) async throws -> FileDigest {
        let download = Download(destination: destination, algorithm: algorithm)
        let session = URLSession(configuration: .ephemeral, delegate: download, delegateQueue: download.queue)
        defer { session.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { continuation in
            download.queue.addOperation {
                do {
                    let request = try download.prepare(url)
                    download.continuation = continuation
                    session.dataTask(with: request).resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Opens the destination, hashes what an earlier attempt left there, and asks for the rest.
    private func prepare(_ url: URL) throws -> URLRequest {
        if !FileManager.default.fileExists(atPath: destination.path) {
            FileManager.default.createFile(atPath: destination.path, contents: nil)
        }
        let handle = try FileHandle(forUpdating: destination)
        self.handle = handle
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(chunk)
            resumedFrom += UInt64(chunk.count)
        }
        var request = URLRequest(url: url)
        if resumedFrom > 0, url.scheme == "https" || url.scheme == "http" {
            request.setValue("bytes=\(resumedFrom)-", forHTTPHeaderField: "Range")
        }
        return request
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            restartIfResumed()
            completionHandler(.allow)
            return
        }
        switch http.statusCode {
        case 206:
            completionHandler(.allow)
        case 200:
            // The server sent the whole file, not the rest of it.
            restartIfResumed()
            completionHandler(.allow)
        default:
            failure = ImageError.downloadFailed("HTTP \(http.statusCode) from \(response.url?.absoluteString ?? "")")
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil, let handle else { return }
        do {
            try handle.write(contentsOf: data)
            hasher.update(data)
        } catch {
            failure = ImageError.writeFailed(destination.path, error.localizedDescription)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        try? handle?.synchronize()
        try? handle?.close()
        handle = nil
        if let failure = failure ?? error.map({ ImageError.downloadFailed($0.localizedDescription) }) {
            continuation?.resume(throwing: failure)
        } else {
            continuation?.resume(returning: hasher.finalize())
        }
        continuation = nil
    }

    private func restartIfResumed() {
        guard resumedFrom > 0, let handle else { return }
        try? handle.truncate(atOffset: 0)
        hasher = StreamingHasher(hasher.algorithm)
        resumedFrom = 0
    }
}

/// SHA-256 or SHA-512 over data that arrives in pieces.
struct StreamingHasher {
    let algorithm: DigestAlgorithm
    private var sha256 = SHA256()
    private var sha512 = SHA512()

    init(_ algorithm: DigestAlgorithm) {
        self.algorithm = algorithm
    }

    mutating func update(_ data: Data) {
        switch algorithm {
        case .sha256: sha256.update(data: data)
        case .sha512: sha512.update(data: data)
        }
    }

    func finalize() -> FileDigest {
        let bytes: [UInt8] =
            switch algorithm {
            case .sha256: Array(sha256.finalize())
            case .sha512: Array(sha512.finalize())
            }
        return FileDigest(algorithm: algorithm, hex: bytes.map { String(format: "%02x", $0) }.joined())
    }
}
