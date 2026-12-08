import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import Synchronization
import Testing

@testable import OSMatesImages

// Downloads report their progress, stop when cancelled and resume from what they kept (ADR-0047). Each test has a
// host of the stub server to itself, so they run at once.
@Suite(.timeLimit(.minutes(1))) final class ImageDownloadTests {
    // Made once: every test serves the same disk.
    static let disk = SyntheticImages.bootableDisk(size: 10 << 20)
    static let hex = SHA512.hash(data: disk).map { String(format: "%02x", $0) }.joined()

    let root: URL
    let server = ImageServer.Site()
    let cache: ImageCache
    let image: GuestImage
    let configuration: URLSessionConfiguration

    var disk: Data { Self.disk }
    var hex: String { Self.hex }

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-download-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ImageServer.self]
        self.configuration = configuration
        cache = ImageCache(
            directory: root.appending(path: "cache", directoryHint: .isDirectory), configuration: configuration,
            unpacker: .inThisProcess)
        image = GuestImage(
            id: "served", title: "Served", url: server.url("/disk.raw"), checksums: server.url("/SHA512SUMS"),
            digestAlgorithm: .sha512, format: .raw)
        server.reset(files: ["/disk.raw": Self.disk, "/SHA512SUMS": Data("\(Self.hex)  disk.raw\n".utf8)])
    }

    deinit {
        server.close()
        try? FileManager.default.removeItem(at: root)
    }

    var partial: URL {
        cache.directory.appending(path: "served-sha512-\(hex).download")
    }

    @Test func reportsDownloadProgress() async throws {
        let steps = Mutex<[CreationStep]>([])

        _ = try await cache.baseImage(of: image, limit: .max) { step in steps.withLock { $0.append(step) } }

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
        server.stall("/disk.raw", after: 1 << 20)
        let (cache, image) = (cache, image)
        let download = Task { try await cache.baseImage(of: image, limit: .max) { _ in } }
        try await eventually { Self.size(of: partial) == 1 << 20 }

        download.cancel()

        await #expect(throws: CancellationError.self) { try await download.value }
        let kept = try Data(contentsOf: partial)
        #expect(kept.count == 1 << 20 && kept == disk.prefix(1 << 20))
        #expect(server.requests(for: "/disk.raw") == 1, "a cancelled download is not tried again")
    }

    @Test func resumedDownloadReportsFromItsOffset() async throws {
        try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
        try disk.prefix(3 << 20).write(to: partial)
        let steps = Mutex<[CreationStep]>([])

        let base = try await cache.baseImage(of: image, limit: .max) { step in steps.withLock { $0.append(step) } }

        #expect(server.ranges(for: "/disk.raw") == ["bytes=\(3 << 20)-"])
        #expect(steps.withLock { $0.first } == .downloading(received: 3 << 20, total: UInt64(disk.count)))
        #expect(try Data(contentsOf: base.url) == disk)
    }

    // A partial file that holds the whole image gets a 416 for the range after its end, and is used as it is.
    @Test func finishesADownloadThatWasWholeAlready() async throws {
        try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
        try disk.write(to: partial)

        let base = try await cache.baseImage(of: image, limit: .max) { _ in }

        #expect(server.ranges(for: "/disk.raw") == ["bytes=\(disk.count)-"])
        #expect(server.requests(for: "/disk.raw") == 1)
        #expect(try Data(contentsOf: base.url) == disk)
    }

    @Test func readsA416sCompleteLengthAsDigitsAlone() throws {
        func length(_ range: String) throws -> UInt64? {
            let response = try #require(
                HTTPURLResponse(
                    url: url("/disk.raw"), statusCode: 416, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Range": range]))
            return Download.completeLength(of: response)
        }
        #expect(try length("bytes */4096") == 4096)
        for range in ["bytes */+4096", "bytes */-0", "bytes */"] {
            #expect(try length(range) == nil, "\(range)")
        }
    }

    // A partial file longer than the image cannot be resumed: it is fetched again from the start.
    @Test func startsOverWhenTheServerRefusesTheRange() async throws {
        try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
        try (disk + Data(count: 1024)).write(to: partial)

        let base = try await cache.baseImage(of: image, limit: .max) { _ in }

        #expect(server.ranges(for: "/disk.raw") == ["bytes=\(disk.count + 1024)-"])
        #expect(server.requests(for: "/disk.raw") == 2, "the range, then the whole file")
        #expect(try Data(contentsOf: base.url) == disk)
    }

    // Two creations of one image share its download.
    @Test func sharesOneDownloadBetweenCreationsOfAnImage() async throws {
        let (cache, image) = (cache, image)
        async let first = cache.baseImage(of: image, limit: .max) { _ in }
        async let second = cache.baseImage(of: image, limit: .max) { _ in }

        let (a, b) = try await (first, second)

        #expect(a == b)
        #expect(try Data(contentsOf: a.url) == disk)
        #expect(server.requests(for: "/disk.raw") == 1)
    }

    // A creation cancelled while another waits for the same image leaves that download going.
    @Test func keepsASharedDownloadForTheCallerThatStays() async throws {
        server.stall("/disk.raw", after: 1 << 20)
        let (cache, image) = (cache, image)
        let (left, stays) = (Heard(), Heard())
        let leaving = Task { try await cache.baseImage(of: image, limit: .max) { _ in left.note() } }
        let staying = Task { try await cache.baseImage(of: image, limit: .max) { _ in stays.note() } }
        // A caller that joins the download hears its progress so far, or its first.
        try await eventually { left.any && stays.any && Self.size(of: partial) == 1 << 20 }

        leaving.cancel()

        await #expect(throws: CancellationError.self) { try await leaving.value }
        #expect(server.requests(for: "/disk.raw") == 1)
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

        _ = try await cache.baseImage(of: image, limit: .max) { _ in }

        #expect(!FileManager.default.fileExists(atPath: older.path))
        #expect(await cache.downloadedPart(of: image) == 0)
    }

    // ADR-0090: an image and every small file around it come over HTTPS, redirects too, and small files stop at 1 MiB.
    @Test func followsRedirectsToHTTPSOnly() async throws {
        var moved = image
        moved.url = server.url("/moved.raw")
        moved.checksums = server.url("/SHA512SUMS")
        server.reset(files: ["/disk.raw": disk, "/SHA512SUMS": Data("\(hex)  moved.raw\n".utf8)])
        server.redirect("/moved.raw", to: server.url("/disk.raw"))
        #expect(try await Data(contentsOf: cache.baseImage(of: moved, limit: .max) { _ in }.url) == disk)

        server.redirect("/insecure.raw", to: server.url("/disk.raw", scheme: "http"))
        let insecure = server.url("/insecure.raw")
        await #expect(throws: ImageError.insecureSource(server.url("/disk.raw", scheme: "http"))) {
            _ = try await Download.fetch(
                insecure, to: root.appending(path: "insecure"), algorithm: .sha256, configuration: configuration)
        }
        await #expect(throws: ImageError.insecureSource(server.url("/disk.raw", scheme: "http"))) {
            _ = try await Download.small(insecure, configuration: configuration)
        }
        #expect(await Download.contentLength(of: insecure, configuration: configuration) == nil)
        server.redirect("/sums", to: server.url("/SHA512SUMS"))
        let (sums, _) = try await Download.small(server.url("/sums"), configuration: configuration)
        #expect(String(decoding: sums, as: UTF8.self).contains("moved.raw"))
    }

    @Test func smallFetchesStopAtTheirLimit() async throws {
        server.sendEndlessly("/endless")
        let endless = server.url("/endless")
        await #expect(throws: ImageError.responseTooLarge(endless)) {
            _ = try await Download.small(endless, configuration: configuration)
        }
        server.reset(files: ["/huge": Data(count: 16)])
        server.claim(2 << 20, for: "/huge")
        let huge = server.url("/huge")
        await #expect(throws: ImageError.responseTooLarge(huge)) {
            _ = try await Download.small(huge, configuration: configuration)
        }
    }

    @Test func aDownloadStopsPastTheRoomLeft() async throws {
        await #expect(throws: ImageError.roomExceeded(needed: UInt64(disk.count), available: 1 << 20)) {
            _ = try await Download.fetch(
                image.url, to: root.appending(path: "limited"), algorithm: .sha512, limit: 1 << 20,
                configuration: configuration)
        }
        server.sendEndlessly("/endless")
        await #expect {
            _ = try await Download.fetch(
                server.url("/endless"), to: root.appending(path: "endless"), algorithm: .sha256,
                limit: 2 << 20, configuration: configuration)
        } throws: { error in
            if case ImageError.roomExceeded(let needed, 2 << 20) = error { needed > 2 << 20 } else { false }
        }
    }

    @Test func knowsCachedImagesAndTheirSize() async throws {
        #expect(await !cache.isCached(image))
        #expect(await cache.downloadSize(of: image.url) == UInt64(disk.count))

        _ = try await cache.baseImage(of: image, limit: .max) { _ in }

        #expect(await cache.isCached(image))
    }
}

extension ImageDownloadTests {
    // A partial download's bytes, which the download writes before it reads more.
    static func size(of file: URL) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int) ?? 0
    }
}

// Whether a caller's progress said anything yet.
final class Heard: Sendable {
    private let heard = Mutex(false)

    var any: Bool { heard.withLock { $0 } }

    func note() {
        heard.withLock { $0 = true }
    }
}

// A web server with HEAD and byte ranges that can stop sending partway, at a host for each test.
final class ImageServer: URLProtocol, @unchecked Sendable {
    // Unchecked: URLProtocol is not Sendable; `sites` is the only shared state and is locked.
    fileprivate struct State {
        var files: [String: Data] = [:]
        var requests: [URLRequest] = []
        var stall: (String, Int)?
        // Paths answered with a redirect to another URL, with a Content-Length larger than what is sent, or with
        // bytes sent until the client cancels.
        var redirects: [String: URL] = [:]
        var claimedLengths: [String: Int] = [:]
        var endless: Set<String> = []
        // Paths whose requests fail as they do offline.
        var unreachable: Set<String> = []
    }

    // One test's host: its files and the requests it took.
    final class Site: Sendable {
        let host = "images-\(UUID().uuidString.lowercased().prefix(12)).test"
        fileprivate let state = Mutex(State())

        init() {
            ImageServer.sites.withLock { $0[host] = self }
        }

        // The host answers nothing once its test ends.
        func close() {
            _ = ImageServer.sites.withLock { $0.removeValue(forKey: host) }
        }

        func url(_ path: String, scheme: String = "https") -> URL {
            URL(string: "\(scheme)://\(host)\(path)")!
        }

        func reset(files: [String: Data]) {
            state.withLock { $0 = State(files: files) }
        }

        func redirect(_ path: String, to target: URL) {
            state.withLock { $0.redirects[path] = target }
        }

        func claim(_ length: Int, for path: String) {
            state.withLock { $0.claimedLengths[path] = length }
        }

        func sendEndlessly(_ path: String) {
            state.withLock { _ = $0.endless.insert(path) }
        }

        func fail(_ path: String) {
            state.withLock { _ = $0.unreachable.insert(path) }
        }

        var allRequests: [URLRequest] {
            state.withLock { $0.requests }
        }

        func stall(_ path: String, after bytes: Int) {
            state.withLock { $0.stall = (path, bytes) }
        }

        func requests(for path: String) -> Int {
            state.withLock { $0.requests.filter { $0.url?.path == path && $0.httpMethod != "HEAD" }.count }
        }

        func ranges(for path: String) -> [String] {
            state.withLock {
                $0.requests.filter { $0.url?.path == path }.compactMap { $0.value(forHTTPHeaderField: "Range") }
            }
        }
    }

    private static let sites = Mutex<[String: Site]>([:])

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return sites.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let site = Self.sites.withLock({ $0[url.host ?? ""] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (file, stallAfter, redirect, claimed, endless, unreachable) = site.state.withLock { state in
            state.requests.append(request)
            return (
                state.files[url.path], state.stall.flatMap { $0.0 == url.path ? $0.1 : nil },
                state.redirects[url.path], state.claimedLengths[url.path], state.endless.contains(url.path),
                state.unreachable.contains(url.path)
            )
        }
        if unreachable {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        if let redirect {
            let moved = HTTPURLResponse(
                url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": redirect.absoluteString])!
            var next = URLRequest(url: redirect)
            next.httpMethod = request.httpMethod
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: moved)
            return
        }
        if endless {
            client?.urlProtocol(
                self,
                didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!,
                cacheStoragePolicy: .notAllowed)
            for _ in 0..<64 {
                client?.urlProtocol(self, didLoad: Data(repeating: 0x61, count: 64 << 10))
            }
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if let claimed, let file {
            client?.urlProtocol(self, didReceive: response(url, 200, length: claimed), cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: file)
            client?.urlProtocolDidFinishLoading(self)
            return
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

// Disk images by URL (ADR-0090).
extension ImageDownloadTests {
    var qcow2: Data { SyntheticImages.qcow2(disk) }

    var qcow2Digest: FileDigest {
        FileDigest(algorithm: .sha256, hex: SHA256.hash(data: qcow2).map { String(format: "%02x", $0) }.joined())
    }

    func url(_ path: String) -> URL {
        server.url(path)
    }

    func urlPartial(_ digest: FileDigest) -> URL {
        cache.directory.appending(path: "url-\(digest.algorithm.rawValue)-\(digest.hex).download")
    }

    @Test func downloadsADiskImageByURLAndRecordsItWithoutTheQuery() async throws {
        server.reset(files: ["/os.qcow2": qcow2])
        let source = DiskImageSource.download(url("/os.qcow2?X-Amz-Signature=secret"), checksum: .digest(qcow2Digest))
        let base = try await cache.diskImage(source, file: nil, digest: qcow2Digest, limit: .max) { _ in }
        #expect(try Data(contentsOf: base.url) == disk)
        #expect(base.digest == qcow2Digest && base.info.format == .qcow2)
        let record = try String(
            contentsOf: base.url.deletingLastPathComponent().appending(path: "image.json"), encoding: .utf8)
        #expect(record.contains("os.qcow2") && !record.contains("Signature") && record.contains("\"image\":\"linux\""))
        #expect(!FileManager.default.fileExists(atPath: urlPartial(qcow2Digest).path))
        // A second creation from the same source is the entry, without a request.
        let requests = server.allRequests.count
        #expect(try await cache.diskImage(source, file: nil, digest: qcow2Digest, limit: .max) { _ in } == base)
        #expect(server.allRequests.count == requests)
        // Offline, a given digest still names the entry.
        server.reset(files: [:])
        #expect(try await cache.diskImage(source, file: nil, digest: qcow2Digest, limit: .max) { _ in } == base)
    }

    @Test func resolvesDigestsFromEachChecksumForm() async throws {
        let hex = qcow2Digest.hex
        server.reset(files: [
            "/gnu/SHA256SUMS": Data("\(hex) *os.qcow2\n".utf8),
            "/bsd/CHECKSUM": Data("# Rocky\nSHA256 (os.qcow2) = \(hex)\n".utf8),
            "/alone/os.qcow2.sha256": Data("\(hex)\n".utf8),
        ])
        for list in ["/gnu/SHA256SUMS", "/bsd/CHECKSUM", "/alone/os.qcow2.sha256"] {
            let folder = (list as NSString).deletingLastPathComponent
            let digest = try await cache.resolveDigest(.list(url(list)), image: url("\(folder)/os.qcow2"))
            #expect(digest == qcow2Digest, "\(list)")
        }
        await #expect(throws: (any Error).self) {
            _ = try await cache.resolveDigest(.list(url("/gnu/SHA256SUMS")), image: url("/gnu/other.qcow2"))
        }
    }

    @Test func deletesADownloadThatDoesNotMatchAndResumesAPartial() async throws {
        server.reset(files: ["/os.qcow2": qcow2])
        let wrong = FileDigest(algorithm: .sha256, hex: String(repeating: "0", count: 64))
        await #expect(throws: ImageError.self) {
            _ = try await cache.diskImage(
                .download(url("/os.qcow2"), checksum: .digest(wrong)), file: nil, digest: wrong, limit: .max
            ) { _ in }
        }
        #expect(!FileManager.default.fileExists(atPath: urlPartial(wrong).path))
        try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
        let half = qcow2.count / 2
        try qcow2.prefix(half).write(to: urlPartial(qcow2Digest))
        #expect(await cache.downloadedPart(of: qcow2Digest) == UInt64(half))
        _ = try await cache.diskImage(
            .download(url("/os.qcow2"), checksum: .digest(qcow2Digest)), file: nil, digest: qcow2Digest, limit: .max
        ) { _ in }
        #expect(server.ranges(for: "/os.qcow2") == ["bytes=\(half)-"])
    }

    // Partials of URLs are named by digest, so that no catalog download or other URL removes them.
    @Test func keepsAURLPartialThroughOtherDownloads() async throws {
        try FileManager.default.createDirectory(at: cache.directory, withIntermediateDirectories: true)
        let other = FileDigest(algorithm: .sha512, hex: String(repeating: "e", count: 128))
        try Data(count: 4096).write(to: urlPartial(other))
        _ = try await cache.baseImage(of: image, limit: .max) { _ in }
        server.reset(files: ["/os.qcow2": qcow2])
        _ = try await cache.diskImage(
            .download(url("/os.qcow2"), checksum: .digest(qcow2Digest)), file: nil, digest: qcow2Digest, limit: .max
        ) { _ in }
        #expect(FileManager.default.fileExists(atPath: urlPartial(other).path))
        await cache.removePartial(other)
        #expect(!FileManager.default.fileExists(atPath: urlPartial(other).path))
    }

    @Test func refusesHTTPAndARedirectToIt() async throws {
        await #expect(throws: ImageError.insecureSource(server.url("/os.qcow2", scheme: "http"))) {
            _ = try await cache.diskImage(
                .download(server.url("/os.qcow2", scheme: "http"), checksum: .digest(qcow2Digest)), file: nil,
                digest: qcow2Digest, limit: .max
            ) { _ in }
        }
        server.reset(files: ["/os.qcow2": qcow2])
        server.redirect("/moved.qcow2", to: server.url("/os.qcow2", scheme: "http"))
        await #expect(throws: ImageError.insecureSource(server.url("/os.qcow2", scheme: "http"))) {
            _ = try await cache.diskImage(
                .download(url("/moved.qcow2"), checksum: .digest(qcow2Digest)), file: nil, digest: qcow2Digest,
                limit: .max
            ) { _ in }
        }
    }

    // Offline, a checksum file that does not answer gives the newest entry made from the same URL, without query; a
    // server that answers with an error status does not.
    @Test func fallsBackToTheEntryOfTheSameURLOffline() async throws {
        server.reset(files: ["/os.qcow2": qcow2, "/SHA256SUMS": Data("\(qcow2Digest.hex)  os.qcow2\n".utf8)])
        let digest = try await cache.resolveDigest(.list(url("/SHA256SUMS")), image: url("/os.qcow2?a=1"))
        _ = try await cache.diskImage(
            .download(url("/os.qcow2?a=1"), checksum: .list(url("/SHA256SUMS"))), file: nil, digest: digest,
            limit: .max
        ) { _ in }
        server.reset(files: [:])
        await #expect(throws: ImageError.checksumUnavailable("HTTP 404 from \(url("/SHA256SUMS"))")) {
            _ = try await cache.resolveDigest(.list(url("/SHA256SUMS")), image: url("/os.qcow2?b=2"))
        }
        server.fail("/SHA256SUMS")
        #expect(try await cache.resolveDigest(.list(url("/SHA256SUMS")), image: url("/os.qcow2?b=2")) == qcow2Digest)
        await #expect(throws: (any Error).self) {
            _ = try await cache.resolveDigest(.list(url("/SHA256SUMS")), image: url("/elsewhere.qcow2"))
        }
    }

    // A redirect's target is named without its query, where a signed URL keeps its credentials.
    @Test func namesAnInsecureRedirectWithoutItsQuery() async throws {
        server.redirect("/signed.qcow2", to: URL(string: "http://mirror.test/os.qcow2?sig=secret")!)
        await #expect {
            _ = try await cache.diskImage(
                .download(url("/signed.qcow2"), checksum: .digest(qcow2Digest)), file: nil, digest: qcow2Digest,
                limit: .max
            ) { _ in }
        } throws: { error in
            let text = String(describing: error)
            return text.contains("http://mirror.test/os.qcow2") && !text.contains("secret")
        }
    }

    // The room is measured with a partial file kept, so a resume needs room only for the rest; the download stays
    // until the unpack ends, so the unpack has only what the download left.
    @Test func countsWhatTheDownloadAddsAgainstTheRoom() async throws {
        server.reset(files: ["/os.qcow2": qcow2])
        let half = qcow2.count / 2
        let partial = root.appending(path: "resumed")
        try qcow2.prefix(half).write(to: partial)
        _ = try await Download.fetch(
            url("/os.qcow2"), to: partial, algorithm: .sha256, limit: UInt64(qcow2.count - half),
            configuration: configuration)
        #expect(try Data(contentsOf: partial) == qcow2)

        await #expect {
            _ = try await cache.diskImage(
                .download(url("/os.qcow2"), checksum: .digest(qcow2Digest)), file: nil, digest: qcow2Digest,
                limit: UInt64(qcow2.count + (16 << 10))
            ) { _ in }
        } throws: { error in
            if case ServiceError.insufficientSpace = error { true } else { false }
        }
    }

    @Test func offersTheChecksumFileThatListsTheImage() async throws {
        server.reset(files: [
            "/os.qcow2.sha256": Data("\(qcow2Digest.hex)  os.qcow2\n".utf8),
            "/SHA256SUMS": Data("\(qcow2Digest.hex)  other.qcow2\n".utf8),
        ])
        #expect(await cache.offeredChecksum(for: url("/os.qcow2?x=1")) == url("/os.qcow2.sha256"))
        #expect(await cache.offeredChecksum(for: url("/missing.qcow2")) == nil)
    }
}
