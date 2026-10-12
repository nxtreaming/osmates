import CryptoKit
import Foundation
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesImages

// Downloads report their progress, stop when cancelled and resume from what they kept (ADR-0047).
@Suite(.serialized, .timeLimit(.minutes(1))) final class ImageDownloadTests {
    let root: URL
    let cache: ImageCache
    let disk: Data
    let image: GuestImage

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-download-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImageServer.self]
        cache = ImageCache(
            directory: root.appending(path: "cache", directoryHint: .isDirectory), configuration: configuration)
        var disk = Data(repeating: 0, count: 10 << 20)
        disk.replaceSubrange(0..<4, with: Data("BOOT".utf8))
        disk.replaceSubrange((9 << 20)..<(9 << 20) + 4, with: Data("DATA".utf8))
        self.disk = disk
        let hex = SHA512.hash(data: disk).map { String(format: "%02x", $0) }.joined()
        image = GuestImage(
            id: "served", title: "Served", url: URL(string: "https://images.test/disk.raw")!,
            checksums: URL(string: "https://images.test/SHA512SUMS")!, digestAlgorithm: .sha512, format: .raw)
        ImageServer.reset(files: ["/disk.raw": disk, "/SHA512SUMS": Data("\(hex)  disk.raw\n".utf8)])
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    var partial: URL {
        let hex = SHA512.hash(data: disk).map { String(format: "%02x", $0) }.joined()
        return cache.directory.appending(path: "served-sha512-\(hex).download")
    }

    @Test func reportsDownloadProgress() async throws {
        let steps = Mutex<[CreationStep]>([])

        _ = try await cache.baseImage(of: image) { step in steps.withLock { $0.append(step) } }

        let reported = steps.withLock { $0 }
        let total = UInt64(disk.count)
        #expect(reported.first == .downloading(received: 0, total: total))
        #expect(reported.contains(.downloading(received: total, total: total)))
        #expect(Array(reported.suffix(2)) == [.verifying, .unpacking])
        let received = reported.compactMap { step -> UInt64? in
            if case .downloading(let received, _) = step { received } else { nil }
        }
        #expect(received == received.sorted())
    }

    @Test func cancellingADownloadKeepsThePartialFile() async throws {
        ImageServer.stall("/disk.raw", after: 1 << 20)
        let started = Mutex(false)
        let (cache, image) = (cache, image)
        let download = Task {
            try await cache.baseImage(of: image) { step in
                if case .downloading(let received, _) = step, received > 0 { started.withLock { $0 = true } }
            }
        }
        for _ in 0..<500 where !started.withLock({ $0 }) && !FileManager.default.fileExists(atPath: partial.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))

        download.cancel()

        await #expect(throws: CancellationError.self) { try await download.value }
        let kept = try Data(contentsOf: partial)
        #expect(kept.count == 1 << 20 && kept == disk.prefix(1 << 20))
        #expect(ImageServer.requests(for: "/disk.raw") == 1, "a cancelled download is not tried again")
    }

    @Test func resumedDownloadReportsFromItsOffset() async throws {
        try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
        try disk.prefix(3 << 20).write(to: partial)
        let steps = Mutex<[CreationStep]>([])

        let base = try await cache.baseImage(of: image) { step in steps.withLock { $0.append(step) } }

        #expect(ImageServer.ranges(for: "/disk.raw") == ["bytes=\(3 << 20)-"])
        #expect(steps.withLock { $0.first } == .downloading(received: 3 << 20, total: UInt64(disk.count)))
        #expect(try Data(contentsOf: base.url) == disk)
    }

    // A partial file that holds the whole image gets a 416 for the range after its end, and is used as it is.
    @Test func finishesADownloadThatWasWholeAlready() async throws {
        try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
        try disk.write(to: partial)

        let base = try await cache.baseImage(of: image) { _ in }

        #expect(ImageServer.ranges(for: "/disk.raw") == ["bytes=\(disk.count)-"])
        #expect(ImageServer.requests(for: "/disk.raw") == 1)
        #expect(try Data(contentsOf: base.url) == disk)
    }

    // A partial file longer than the image cannot be resumed: it is fetched again from the start.
    @Test func startsOverWhenTheServerRefusesTheRange() async throws {
        try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
        try (disk + Data(count: 1024)).write(to: partial)

        let base = try await cache.baseImage(of: image) { _ in }

        #expect(ImageServer.ranges(for: "/disk.raw") == ["bytes=\(disk.count + 1024)-"])
        #expect(ImageServer.requests(for: "/disk.raw") == 2, "the range, then the whole file")
        #expect(try Data(contentsOf: base.url) == disk)
    }

    // Two creations of one image share its download.
    @Test func sharesOneDownloadBetweenCreationsOfAnImage() async throws {
        let (cache, image) = (cache, image)
        async let first = cache.baseImage(of: image) { _ in }
        async let second = cache.baseImage(of: image) { _ in }

        let (a, b) = try await (first, second)

        #expect(a == b)
        #expect(try Data(contentsOf: a.url) == disk)
        #expect(ImageServer.requests(for: "/disk.raw") == 1)
    }

    // A creation cancelled while another waits for the same image leaves that download going.
    @Test func keepsASharedDownloadForTheCallerThatStays() async throws {
        ImageServer.stall("/disk.raw", after: 1 << 20)
        let (cache, image) = (cache, image)
        let leaving = Task { try await cache.baseImage(of: image) { _ in } }
        let staying = Task { try await cache.baseImage(of: image) { _ in } }
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: partial.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))

        leaving.cancel()

        await #expect(throws: CancellationError.self) { try await leaving.value }
        #expect(ImageServer.requests(for: "/disk.raw") == 1)
        staying.cancel()
        await #expect(throws: CancellationError.self) { try await staying.value }
        #expect(try Data(contentsOf: partial).count == 1 << 20, "the last caller's cancel keeps the partial file")
    }

    // The partial file of a digest no longer published is never resumed, and goes once another is fetched.
    @Test func removesThePartialFileOfAnOlderDigest() async throws {
        try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
        let older = cache.directory.appending(path: "served-sha512-0123.download")
        try Data(count: 4096).write(to: older)
        #expect(await cache.downloadedPart(of: image) == 4096)

        _ = try await cache.baseImage(of: image) { _ in }

        #expect(!FileManager.default.fileExists(atPath: older.path))
        #expect(await cache.downloadedPart(of: image) == 0)
    }

    @Test func knowsCachedImagesAndTheirSize() async throws {
        #expect(await !cache.isCached(image))
        #expect(await cache.downloadSize(of: image.url) == UInt64(disk.count))

        _ = try await cache.baseImage(of: image) { _ in }

        #expect(await cache.isCached(image))
    }
}

// A web server for one test at a time, with HEAD and byte ranges, that can stop sending partway.
final class ImageServer: URLProtocol, @unchecked Sendable {
    // Unchecked: URLProtocol is not Sendable; `state` is the only shared state and is locked.
    private static let state = Mutex<(files: [String: Data], requests: [URLRequest], stall: (String, Int)?)>(
        ([:], [], nil))

    static func reset(files: [String: Data]) {
        state.withLock { $0 = (files, [], nil) }
    }

    static func stall(_ path: String, after bytes: Int) {
        state.withLock { $0.stall = (path, bytes) }
    }

    static func requests(for path: String) -> Int {
        state.withLock { $0.requests.filter { $0.url?.path == path && $0.httpMethod != "HEAD" }.count }
    }

    static func ranges(for path: String) -> [String] {
        state.withLock {
            $0.requests.filter { $0.url?.path == path }.compactMap { $0.value(forHTTPHeaderField: "Range") }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "images.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else { return }
        let (file, stallAfter) = Self.state.withLock { state in
            state.requests.append(request)
            return (state.files[url.path], state.stall.flatMap { $0.0 == url.path ? $0.1 : nil })
        }
        guard let file else {
            client?.urlProtocol(self, didReceive: response(url, 404, length: 0), cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if request.httpMethod == "HEAD" {
            client?.urlProtocol(
                self, didReceive: response(url, 200, length: file.count), cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        var body = file
        var status = 200
        if let range = request.value(forHTTPHeaderField: "Range"), range.hasPrefix("bytes="),
            let start = Int(range.dropFirst(6).dropLast())
        {
            guard start < file.count else {
                let refusal = HTTPURLResponse(
                    url: url, statusCode: 416, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Range": "bytes */\(file.count)", "Content-Length": "0"])!
                client?.urlProtocol(self, didReceive: refusal, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            body = file.dropFirst(start)
            status = 206
        }
        client?.urlProtocol(
            self, didReceive: response(url, status, length: body.count), cacheStoragePolicy: .notAllowed)
        if let stallAfter {
            client?.urlProtocol(self, didLoad: Data(body.prefix(stallAfter)))
            return
        }
        client?.urlProtocol(self, didLoad: Data(body))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func response(_ url: URL, _ status: Int, length: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(length)"])!
    }
}
