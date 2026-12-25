import Foundation
import OSMatesDomain
import Synchronization

// An OCI registry in the test process, reached through URLSession by a URLProtocol: the distribution spec 1.1's
// endpoints for blobs, uploads (monolithic and chunked), manifests, tags and referrers, its error bodies, and Docker's
// token authentication. Each registry answers on a host of its own, so tests run side by side (ADR-0186, ADR-0197).
public final class FakeOCIRegistry: Sendable {
    public enum Access: Sendable, Hashable {
        case open
        case basic(user: String, password: String)
        // A token server at /token, on the same host or the one `moveTokenServer` names, which takes Basic or, for
        // `<token>`, a refresh token.
        case bearer(user: String, password: String)
    }

    public struct Request: Sendable, Hashable {
        public var method: String
        public var host: String
        public var path: String
        public var authorization: String?
    }

    struct Response {
        var status: Int
        var headers: [String: String] = [:]
        var body = Data()
        var redirect: URL?
    }

    struct Manifest {
        var data: Data
        var mediaType: String
    }

    struct State {
        var access: Access
        var blobs: [String: [OCIDigest: Data]] = [:]
        var manifests: [String: [String: Manifest]] = [:]
        var uploads: [String: (repository: String, data: Data)] = [:]
        var requests: [Request] = []
        var failures: [Int] = []
        var corrupt: Set<OCIDigest> = []
        var tokens: [String: Set<String>] = [:]
        var blobsRedirectTo: String?
        var tokenHost: String?
        var tokenScheme = "https"
        var tokensRedirectTo: String?
        var uploadsBase = ""
        var completedUploads = 0
        var servesReferrers = true
        var tagPage: Int?
    }

    public let host: String
    private let state: Mutex<State>

    // `host` is a loopback address for a registry on this Mac, one of its own in 127.0.0.0/8.
    public init(access: Access = .open, host: String? = nil) {
        self.host = host ?? "registry-\(UUID().uuidString.lowercased().prefix(12)).test"
        state = Mutex(State(access: access))
        Self.served.withLock { $0[self.host] = self }
    }

    // What a URLSession reaches every fake registry through.
    public static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeRegistryProtocol.self]
        return configuration
    }

    static let served = Mutex<[String: FakeOCIRegistry]>([:])

    public func reference(_ repository: String, tag: String? = "latest") -> RegistryReference {
        RegistryReference(registry: host, repository: repository, tag: tag)
    }

    // MARK: - What a test sets and reads

    // The next answers to registry requests, before anything else is looked at.
    public func failNext(_ statuses: [Int]) {
        state.withLock { $0.failures += statuses }
    }

    // A blob served with a byte changed.
    public func corrupt(_ digest: OCIDigest) {
        _ = state.withLock { $0.corrupt.insert(digest) }
    }

    // Blob reads answer 307 to this host, which a second fake registry serves.
    public func redirectBlobs(to host: String) {
        state.withLock { $0.blobsRedirectTo = host }
    }

    // Challenges name a token server on this host instead, as Docker Hub's name auth.docker.io.
    public func moveTokenServer(to host: String, scheme: String = "https") {
        Self.served.withLock { $0[host] = self }
        state.withLock {
            $0.tokenHost = host
            $0.tokenScheme = scheme
        }
    }

    // The token server answers 307 to this host, which a second fake registry serves.
    public func redirectTokens(to host: String) {
        state.withLock { $0.tokensRedirectTo = host }
    }

    // Uploads go on at this origin, such as "http://127.0.0.2", which this registry serves too.
    public func moveUploads(to origin: String) {
        if let host = URL(string: origin)?.host() {
            Self.served.withLock { $0[host] = self }
        }
        state.withLock { $0.uploadsBase = origin }
    }

    // A registry without the referrers API answers 404 there, as the distribution spec says it must.
    public func serveReferrers(_ serves: Bool) {
        state.withLock { $0.servesReferrers = serves }
    }

    // Tag lists answer at most this many a page, with a `Link` to the next.
    public func pageTags(by count: Int?) {
        state.withLock { $0.tagPage = count }
    }

    public func putBlob(_ data: Data, in repository: String) {
        state.withLock { $0.blobs[repository, default: [:]][OCIDigest.of(data)] = data }
    }

    public func blob(_ digest: OCIDigest, in repository: String) -> Data? {
        state.withLock { $0.blobs[repository]?[digest] }
    }

    public func blobs(in repository: String) -> [OCIDigest: Data] {
        state.withLock { $0.blobs[repository] ?? [:] }
    }

    public func putManifest(_ data: Data, mediaType: String, in repository: String, as reference: String) {
        state.withLock { state in
            let manifest = Manifest(data: data, mediaType: mediaType)
            state.manifests[repository, default: [:]][reference] = manifest
            state.manifests[repository, default: [:]][OCIDigest.of(data).description] = manifest
        }
    }

    public func manifest(in repository: String, _ reference: String) -> Data? {
        state.withLock { $0.manifests[repository]?[reference]?.data }
    }

    public var requests: [Request] {
        state.withLock(\.requests)
    }

    public var completedUploads: Int {
        state.withLock(\.completedUploads)
    }

    // MARK: - Answers

    func respond(method: String, url: URL, headers: [String: String], body: Data) -> Response {
        let path = url.path(percentEncoded: false)
        let authorization = headers.first { $0.key.lowercased() == "authorization" }?.value
        let asked = url.host() ?? host
        return state.withLock { state in
            state.requests.append(Request(method: method, host: asked, path: path, authorization: authorization))
            if path == "/token" || asked == state.tokenHost {
                guard path == "/token", asked == state.tokenHost ?? host else {
                    return Self.error(404, "NAME_UNKNOWN", "no such endpoint")
                }
                if let other = state.tokensRedirectTo, let target = URL(string: "https://\(other)/token") {
                    return Response(status: 307, headers: ["Location": target.absoluteString], redirect: target)
                }
                return Self.token(&state, method: method, url: url, authorization: authorization, body: body)
            }
            if !state.failures.isEmpty {
                let status = state.failures.removeFirst()
                return Self.error(status, "UNAVAILABLE", "the fake registry was told to fail")
            }
            guard path.hasPrefix("/v2/") else { return Self.error(404, "NAME_UNKNOWN", "no such endpoint") }
            if path == "/v2/" { return Response(status: 200) }
            guard let route = Route(path: path, method: method) else {
                return Self.error(404, "NAME_UNKNOWN", "no such endpoint")
            }
            if let refusal = Self.check(&state, authorization: authorization, route: route, host: host) {
                return refusal
            }
            return Self.serve(&state, route: route, method: method, url: url, headers: headers, body: body)
        }
    }

    struct Route {
        enum Kind {
            case blob(String)
            case uploads
            case upload(String)
            case manifest(String)
            case tags
            case referrers(String)
        }

        var repository: String
        var kind: Kind
        var pushes: Bool

        init?(path: String, method: String) {
            let rest = path.dropFirst("/v2/".count)
            pushes = !["GET", "HEAD"].contains(method)
            if let range = rest.range(of: "/blobs/uploads/") {
                repository = String(rest[..<range.lowerBound])
                let id = String(rest[range.upperBound...])
                kind = id.isEmpty ? .uploads : .upload(id)
            } else if let range = rest.range(of: "/blobs/", options: .backwards) {
                repository = String(rest[..<range.lowerBound])
                kind = .blob(String(rest[range.upperBound...]))
            } else if let range = rest.range(of: "/manifests/", options: .backwards) {
                repository = String(rest[..<range.lowerBound])
                kind = .manifest(String(rest[range.upperBound...]))
            } else if rest.hasSuffix("/tags/list") {
                repository = String(rest.dropLast("/tags/list".count))
                kind = .tags
            } else if let range = rest.range(of: "/referrers/", options: .backwards) {
                repository = String(rest[..<range.lowerBound])
                kind = .referrers(String(rest[range.upperBound...]))
            } else {
                return nil
            }
            guard !repository.isEmpty else { return nil }
        }
    }

    private static func check(_ state: inout State, authorization: String?, route: Route, host: String) -> Response? {
        let action = route.pushes ? "push" : "pull"
        switch state.access {
        case .open:
            return nil
        case .basic(let user, let password):
            if authorization == basic(user, password) { return nil }
            return Response(
                status: 401, headers: ["WWW-Authenticate": "Basic realm=\"fake\""],
                body: errorBody("UNAUTHORIZED", "authentication required"))
        case .bearer:
            if let authorization, authorization.hasPrefix("Bearer "),
                state.tokens[String(authorization.dropFirst(7))]?.contains("\(route.repository):\(action)") == true
            {
                return nil
            }
            let actions = route.pushes ? "pull,push" : "pull"
            return Response(
                status: 401,
                headers: [
                    "WWW-Authenticate":
                        "Bearer realm=\"\(state.tokenScheme)://\(state.tokenHost ?? host)/token\",service=\"\(host)\",scope=\"repository:"
                        + "\(route.repository):\(actions)\""
                ],
                body: errorBody("UNAUTHORIZED", "authentication required"))
        }
    }

    private static func token(
        _ state: inout State, method: String, url: URL, authorization: String?, body: Data
    ) -> Response {
        guard case .bearer(let user, let password) = state.access else { return error(404, "NAME_UNKNOWN", "") }
        var parameters: [String: String] = [:]
        var form = URLComponents()
        form.percentEncodedQuery = method == "POST" ? String(decoding: body, as: UTF8.self) : url.query()
        for item in form.queryItems ?? [] {
            parameters[item.name] = item.value
        }
        let granted =
            method == "POST"
            ? user == RegistryCredential.identityTokenUser && parameters["grant_type"] == "refresh_token"
                && parameters["refresh_token"] == password
            : authorization == basic(user, password)
        guard granted else { return error(401, "UNAUTHORIZED", "wrong credentials") }
        var scopes: Set<String> = []
        if let scope = parameters["scope"] {
            let parts = scope.split(separator: ":")
            if parts.count == 3, parts[0] == "repository" {
                for action in parts[2].split(separator: ",") {
                    scopes.insert("\(parts[1]):\(action)")
                }
            }
        }
        let token = "token-" + UUID().uuidString.lowercased()
        state.tokens[token] = scopes
        let key = method == "POST" ? "access_token" : "token"
        return Response(
            status: 200, headers: ["Content-Type": "application/json"],
            body: Data("{\"\(key)\":\"\(token)\",\"expires_in\":300}".utf8))
    }

    private static func serve(
        _ state: inout State, route: Route, method: String, url: URL, headers: [String: String], body: Data
    ) -> Response {
        let repository = route.repository
        switch (route.kind, method) {
        case (.blob(let text), "GET"), (.blob(let text), "HEAD"):
            guard let digest = OCIDigest(text) else { return error(400, "DIGEST_INVALID", "not a digest") }
            guard var data = state.blobs[repository]?[digest] else {
                return error(404, "BLOB_UNKNOWN", "blob unknown to registry")
            }
            if method == "GET", let other = state.blobsRedirectTo,
                let target = URL(string: "https://\(other)/v2/\(repository)/blobs/\(digest)")
            {
                return Response(status: 307, headers: ["Location": target.absoluteString], redirect: target)
            }
            if state.corrupt.contains(digest), !data.isEmpty {
                data[data.startIndex] ^= 0xFF
            }
            return Response(
                status: 200,
                headers: [
                    "Content-Length": String(data.count), "Docker-Content-Digest": digest.description,
                    "Content-Type": "application/octet-stream",
                ],
                body: method == "HEAD" ? Data() : data)
        case (.uploads, "POST"):
            let id = UUID().uuidString.lowercased()
            state.uploads[id] = (repository, Data())
            return Response(
                status: 202,
                headers: [
                    "Location": "\(state.uploadsBase)/v2/\(repository)/blobs/uploads/\(id)?_state=fake",
                    "Docker-Upload-UUID": id,
                    "Range": "0-0", "Content-Length": "0",
                ])
        case (.upload(let id), "PATCH"):
            guard state.uploads[id]?.repository == repository else {
                return error(404, "BLOB_UPLOAD_UNKNOWN", "upload unknown")
            }
            state.uploads[id]?.data.append(body)
            let size = state.uploads[id]?.data.count ?? 0
            return Response(
                status: 202,
                headers: [
                    "Location": "/v2/\(repository)/blobs/uploads/\(id)", "Range": "0-\(max(size - 1, 0))",
                    "Docker-Upload-UUID": id,
                ])
        case (.upload(let id), "GET"):
            guard let upload = state.uploads[id], upload.repository == repository else {
                return error(404, "BLOB_UPLOAD_UNKNOWN", "upload unknown")
            }
            return Response(
                status: 204,
                headers: [
                    "Location": "/v2/\(repository)/blobs/uploads/\(id)", "Range": "0-\(max(upload.data.count - 1, 0))",
                ])
        case (.upload(let id), "PUT"):
            guard var upload = state.uploads[id], upload.repository == repository else {
                return error(404, "BLOB_UPLOAD_UNKNOWN", "upload unknown")
            }
            upload.data.append(body)
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard let text = items.first(where: { $0.name == "digest" })?.value, let digest = OCIDigest(text),
                OCIDigest.of(upload.data) == digest
            else { return error(400, "DIGEST_INVALID", "provided digest did not match uploaded content") }
            state.uploads[id] = nil
            state.blobs[repository, default: [:]][digest] = upload.data
            state.completedUploads += 1
            return Response(
                status: 201,
                headers: [
                    "Location": "/v2/\(repository)/blobs/\(digest)", "Docker-Content-Digest": digest.description,
                ])
        case (.upload(let id), "DELETE"):
            state.uploads[id] = nil
            return Response(status: 204)
        case (.tags, "GET"):
            return tags(state, in: repository, url: url)
        case (.referrers(let text), "GET"):
            guard state.servesReferrers else { return error(404, "NAME_UNKNOWN", "no such endpoint") }
            guard let digest = OCIDigest(text) else { return error(400, "DIGEST_INVALID", "not a digest") }
            let wanted = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "artifactType" }?.value
            var seen: Set<OCIDigest> = []
            var referrers: [OCIDescriptor] = []
            for stored in (state.manifests[repository] ?? [:]).values {
                guard let manifest = try? OCIManifest.decode(stored.data), manifest.subject?.digest == digest,
                    seen.insert(OCIDigest.of(stored.data)).inserted,
                    wanted == nil || manifest.artifactType == wanted
                else { continue }
                referrers.append(
                    OCIDescriptor(
                        mediaType: stored.mediaType, digest: OCIDigest.of(stored.data), size: UInt64(stored.data.count),
                        annotations: manifest.annotations, artifactType: manifest.artifactType))
            }
            let body = (try? OCIIndex(manifests: referrers.sorted { $0.digest < $1.digest }).encoded()) ?? Data()
            var headers = ["Content-Type": OCIMediaType.imageIndex]
            if wanted != nil {
                headers["OCI-Filters-Applied"] = "artifactType"
            }
            return Response(status: 200, headers: headers, body: body)
        case (.manifest(let reference), "GET"), (.manifest(let reference), "HEAD"):
            guard let manifest = state.manifests[repository]?[reference] else {
                return error(404, "MANIFEST_UNKNOWN", "manifest unknown")
            }
            return Response(
                status: 200,
                headers: [
                    "Content-Type": manifest.mediaType, "Content-Length": String(manifest.data.count),
                    "Docker-Content-Digest": OCIDigest.of(manifest.data).description,
                ],
                body: method == "HEAD" ? Data() : manifest.data)
        case (.manifest(let reference), "PUT"):
            let type = headers.first { $0.key.lowercased() == "content-type" }?.value ?? ""
            guard let manifest = try? OCIManifest.decode(body), manifest.mediaType == nil || manifest.mediaType == type
            else { return error(400, "MANIFEST_INVALID", "manifest invalid") }
            let referenced = [manifest.config] + manifest.layers
            guard referenced.allSatisfy({ state.blobs[repository]?[$0.digest] != nil }) else {
                return error(400, "MANIFEST_BLOB_UNKNOWN", "blob unknown to registry")
            }
            let digest = OCIDigest.of(body)
            if let pinned = OCIDigest(reference), pinned != digest {
                return error(400, "DIGEST_INVALID", "provided digest did not match uploaded content")
            }
            let stored = Manifest(data: body, mediaType: type)
            state.manifests[repository, default: [:]][reference] = stored
            state.manifests[repository, default: [:]][digest.description] = stored
            return Response(
                status: 201,
                headers: [
                    "Location": "/v2/\(repository)/manifests/\(digest)", "Docker-Content-Digest": digest.description,
                ])
        default:
            return error(405, "UNSUPPORTED", "the operation is unsupported")
        }
    }

    // end-8b: lexical order, `n` and `last`, and a `Link` to the next page when the fake pages them.
    private static func tags(_ state: State, in repository: String, url: URL) -> Response {
        guard let manifests = state.manifests[repository] else {
            return error(404, "NAME_UNKNOWN", "repository name not known to registry")
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let asked = items.first { $0.name == "n" }?.value.flatMap(Int.init)
        let last = items.first { $0.name == "last" }?.value
        let all = manifests.keys.filter { !$0.hasPrefix("sha256:") }.sorted()
        let after = last.map { last in all.filter { $0 > last } } ?? all
        let count = [asked, state.tagPage].compactMap(\.self).min() ?? after.count
        let page = Array(after.prefix(count))
        var headers = ["Content-Type": "application/json"]
        if page.count < after.count, let end = page.last {
            headers["Link"] = "</v2/\(repository)/tags/list?n=\(count)&last=\(end)>; rel=\"next\""
        }
        struct Page: Encodable {
            var name: String
            var tags: [String]
        }
        let body = (try? JSONEncoder().encode(Page(name: repository, tags: page))) ?? Data()
        return Response(status: 200, headers: headers, body: body)
    }

    static func basic(_ user: String, _ password: String) -> String {
        "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
    }

    static func errorBody(_ code: String, _ message: String) -> Data {
        Data("{\"errors\":[{\"code\":\"\(code)\",\"message\":\"\(message)\"}]}".utf8)
    }

    private static func error(_ status: Int, _ code: String, _ message: String) -> Response {
        Response(status: status, headers: ["Content-Type": "application/json"], body: errorBody(code, message))
    }
}

// Hands a request for a fake registry's host to it, and its answer back to URLSession.
final class FakeRegistryProtocol: URLProtocol, @unchecked Sendable {
    // Unchecked: URLProtocol is used by one loading thread at a time, and nothing here is kept after startLoading.

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host() else { return false }
        return FakeOCIRegistry.served.withLock { $0[host] } != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let host = url.host(),
            let registry = FakeOCIRegistry.served.withLock({ $0[host] })
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let answer = registry.respond(
            method: request.httpMethod ?? "GET", url: url, headers: request.allHTTPHeaderFields ?? [:],
            body: request.httpBody ?? Self.read(request.httpBodyStream))
        guard
            let response = HTTPURLResponse(
                url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        if let target = answer.redirect {
            var redirected = request
            redirected.url = target
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !answer.body.isEmpty {
            client?.urlProtocol(self, didLoad: answer.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream?) -> Data {
        guard let stream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
