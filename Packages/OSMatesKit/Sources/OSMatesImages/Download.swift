import CryptoKit
import Foundation
import OSMatesDomain

// Downloads a file to disk while hashing it. A partial file from an earlier attempt is resumed with an HTTP range
// request when the server allows it, and a cancelled download keeps what it fetched for the next one.
final class Download: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    // The bytes the file has, an earlier attempt's included, and the whole file's when the server says.
    typealias Progress = @Sendable (_ received: UInt64, _ expected: UInt64?) -> Void

    // Unchecked: the state below is touched only on `queue`, the session's serial delegate queue.
    private let queue: OperationQueue
    private let destination: URL
    private let progress: Progress?
    private var handle: FileHandle?
    private var hasher: StreamingHasher
    private var resumedFrom: UInt64 = 0
    private var received: UInt64 = 0
    private var reported: UInt64 = 0
    private var expected: UInt64?
    private var failure: (any Error)?
    private var isCancelled = false
    private var source: URL?
    // A range from the end of the partial file was refused: it is whole, or is fetched again from its start.
    private var isWhole = false
    private var startsOver = false
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<FileDigest, any Error>?

    // Progress is reported at most once for this many bytes.
    static let progressStep: UInt64 = 4 << 20

    private init(destination: URL, algorithm: DigestAlgorithm, progress: Progress?) {
        queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        self.destination = destination
        self.progress = progress
        hasher = StreamingHasher(algorithm)
    }

    // Returns the digest of the whole file.
    static func fetch(
        _ url: URL, to destination: URL, algorithm: DigestAlgorithm,
        configuration: URLSessionConfiguration = .ephemeral, progress: Progress? = nil
    ) async throws -> FileDigest {
        let download = Download(destination: destination, algorithm: algorithm, progress: progress)
        let session = URLSession(configuration: configuration, delegate: download, delegateQueue: download.queue)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                download.queue.addOperation {
                    guard !download.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        let request = try download.prepare(url)
                        download.continuation = continuation
                        let task = session.dataTask(with: request)
                        download.task = task
                        task.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            download.queue.addOperation {
                download.isCancelled = true
                download.task?.cancel()
            }
        }
    }

    // The size the server gives for `url`, from a HEAD request.
    static func contentLength(of url: URL, configuration: URLSessionConfiguration = .ephemeral) async -> UInt64? {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let (_, response) = try? await session.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength > 0
        else { return nil }
        return UInt64(response.expectedContentLength)
    }

    // Opens the destination, hashes what an earlier attempt left there, and asks for the rest.
    private func prepare(_ url: URL) throws -> URLRequest {
        if !FileManager.default.fileExists(atPath: destination.path) {
            FileManager.default.createFile(atPath: destination.path, contents: nil)
        }
        let handle = try FileHandle(forUpdating: destination)
        self.handle = handle
        source = url
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(chunk)
            resumedFrom += UInt64(chunk.count)
        }
        received = resumedFrom
        var request = URLRequest(url: url)
        if resumedFrom > 0, url.scheme == "https" || url.scheme == "http" {
            request.setValue("bytes=\(resumedFrom)-", forHTTPHeaderField: "Range")
        }
        return request
    }

    private func report(force: Bool = false) {
        guard let progress, force || received - reported >= Self.progressStep else { return }
        reported = received
        progress(received, expected)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            restartIfResumed()
            expected = response.expectedContentLength > 0 ? UInt64(response.expectedContentLength) : nil
            report(force: true)
            completionHandler(.allow)
            return
        }
        let length = response.expectedContentLength > 0 ? UInt64(response.expectedContentLength) : nil
        switch http.statusCode {
        case 206:
            expected = length.map { $0 + resumedFrom }
            report(force: true)
            completionHandler(.allow)
        case 200:
            // The server sent the whole file, not the rest of it.
            restartIfResumed()
            expected = length
            report(force: true)
            completionHandler(.allow)
        case 416 where resumedFrom > 0:
            if Self.completeLength(of: http) == resumedFrom {
                isWhole = true
                expected = resumedFrom
            } else {
                restartIfResumed()
                startsOver = true
            }
            completionHandler(.cancel)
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
            received += UInt64(data.count)
            report()
        } catch {
            failure = ImageError.writeFailed(destination.path, error.localizedDescription)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if startsOver, !isCancelled, let source {
            startsOver = false
            let task = session.dataTask(with: URLRequest(url: source))
            self.task = task
            task.resume()
            return
        }
        try? handle?.synchronize()
        try? handle?.close()
        handle = nil
        if isCancelled {
            continuation?.resume(throwing: CancellationError())
        } else if isWhole {
            report(force: true)
            continuation?.resume(returning: hasher.finalize())
        } else if let failure = failure ?? error.map({ ImageError.downloadFailed($0.localizedDescription) }) {
            continuation?.resume(throwing: failure)
        } else {
            report(force: true)
            continuation?.resume(returning: hasher.finalize())
        }
        continuation = nil
    }

    // The file's length from a 416's `Content-Range: bytes */<length>`.
    static func completeLength(of response: HTTPURLResponse) -> UInt64? {
        guard let range = response.value(forHTTPHeaderField: "Content-Range"), range.hasPrefix("bytes */") else {
            return nil
        }
        return UInt64(range.dropFirst("bytes */".count))
    }

    private func restartIfResumed() {
        guard resumedFrom > 0, let handle else { return }
        try? handle.truncate(atOffset: 0)
        hasher = StreamingHasher(hasher.algorithm)
        resumedFrom = 0
        received = 0
        reported = 0
    }
}

// SHA-256 or SHA-512 over data that arrives in pieces.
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
