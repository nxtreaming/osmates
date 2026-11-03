import CryptoKit
import Foundation
import OSMatesApplication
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
    // The bytes this download may add to what an earlier attempt kept, which the room was measured with.
    private let limit: UInt64?
    private var source: URL?
    // A range from the end of the partial file was refused: it is whole, or is fetched again from its start.
    private var isWhole = false
    private var startsOver = false
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<FileDigest, any Error>?

    // Progress is reported at most once for this many bytes.
    static let progressStep: UInt64 = 4 << 20

    private init(destination: URL, algorithm: DigestAlgorithm, limit: UInt64?, progress: Progress?) {
        queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        self.destination = destination
        self.progress = progress
        self.limit = limit
        hasher = StreamingHasher(algorithm)
    }

    // Returns the digest of the whole file.
    static func fetch(
        _ url: URL, to destination: URL, algorithm: DigestAlgorithm, limit: UInt64? = nil,
        configuration: URLSessionConfiguration = .ephemeral, progress: Progress? = nil
    ) async throws -> FileDigest {
        let download = Download(destination: destination, algorithm: algorithm, limit: limit, progress: progress)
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
        guard let (_, response) = try? await small(url, method: "HEAD", configuration: configuration),
            (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength > 0
        else { return nil }
        return UInt64(response.expectedContentLength)
    }

    // A checksum file, a file looked for beside an image, a signature or a HEAD request: at most `limit` bytes, over
    // HTTPS and redirects to HTTPS only. The catalog's tests serve file URLs.
    static func small(
        _ url: URL, limit: Int = 1 << 20, method: String = "GET", configuration: URLSessionConfiguration = .ephemeral
    ) async throws -> (Data, URLResponse) {
        guard ["https", "file"].contains(url.scheme?.lowercased()) else { throw ImageError.insecureSource(url) }
        let fetch = SmallFetch(url: url, limit: limit)
        let session = URLSession(configuration: configuration, delegate: fetch, delegateQueue: fetch.queue)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.httpMethod = method
        return try await fetch.run(request, in: session)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let target = request.url, target.scheme?.lowercased() == "https" else {
            failure = ImageError.insecureSource(request.url ?? response.url ?? destination)
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(request)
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
            if let limit, let length, length > limit {
                failure = ImageError.roomExceeded(needed: length, available: limit)
                completionHandler(.cancel)
                return
            }
            report(force: true)
            completionHandler(.allow)
        case 200:
            // The server sent the whole file, not the rest of it.
            restartIfResumed()
            expected = length
            if let limit, let length, length > limit {
                failure = ImageError.roomExceeded(needed: length, available: limit)
                completionHandler(.cancel)
                return
            }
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
            failure =
                failure
                ?? ImageError.downloadFailed(
                    "HTTP \(http.statusCode) from \(response.url.map(ImageURL.shown) ?? "")")
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil, let handle else { return }
        let adding = received - resumedFrom + UInt64(data.count)
        if let limit, adding > limit {
            failure = ImageError.roomExceeded(
                needed: max((expected ?? 0) - min(expected ?? 0, resumedFrom), adding), available: limit)
            dataTask.cancel()
            return
        }
        do {
            try handle.write(contentsOf: data)
            hasher.update(data)
            received += UInt64(data.count)
            report()
        } catch {
            failure =
                OutOfSpace.matches(error)
                ? OutOfSpace.filled(writing: destination)
                : ImageError.writeFailed(destination.path, error.localizedDescription)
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
        let length = range.dropFirst("bytes */".count)
        return length.isASCIIDigits() ? UInt64(length) : nil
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

// A small response read into memory, cancelled past its limit by Content-Length or by the bytes received.
private final class SmallFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    // Unchecked: the state below is touched only on `queue`, the session's serial delegate queue.
    let queue: OperationQueue
    private let url: URL
    private let limit: Int
    private var body = Data()
    private var response: URLResponse?
    private var failure: (any Error)?
    private var task: URLSessionDataTask?
    private var isCancelled = false
    private var continuation: CheckedContinuation<(Data, URLResponse), any Error>?

    init(url: URL, limit: Int) {
        queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        self.url = url
        self.limit = limit
    }

    func run(_ request: URLRequest, in session: URLSession) async throws -> (Data, URLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.addOperation {
                    guard !self.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.continuation = continuation
                    let task = session.dataTask(with: request)
                    self.task = task
                    task.resume()
                }
            }
        } onCancel: {
            queue.addOperation {
                self.isCancelled = true
                self.task?.cancel()
            }
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let target = request.url, target.scheme?.lowercased() == "https" else {
            failure = ImageError.insecureSource(request.url ?? url)
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        self.response = response
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            failure = ImageError.httpStatus(http.statusCode, url)
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > Int64(limit), dataTask.originalRequest?.httpMethod != "HEAD" {
            failure = ImageError.responseTooLarge(url)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        guard body.count + data.count <= limit else {
            failure = ImageError.responseTooLarge(url)
            dataTask.cancel()
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if isCancelled {
            continuation?.resume(throwing: CancellationError())
        } else if let failure {
            continuation?.resume(throwing: failure)
        } else if let error {
            continuation?.resume(throwing: ImageError.unanswered(url, error.localizedDescription))
        } else if let response {
            continuation?.resume(returning: (body, response))
        } else {
            continuation?.resume(throwing: ImageError.unanswered(url, nil))
        }
        continuation = nil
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
