import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// OCI registries through Foundation's URLSession, which takes the Mac's proxies and trust settings: HTTPS to every
// registry but one on this Mac, as Docker allows (ADR-0186).
public struct OCIRegistries: ImageRegistries {
    private let configuration: URLSessionConfiguration
    private let userAgent: String
    private let backoff: Duration

    // `backoff` is the first wait before a request that failed is tried again, doubled each time.
    public init(
        configuration: URLSessionConfiguration = .ephemeral, userAgent: String = "OSMates",
        backoff: Duration = .seconds(1)
    ) {
        self.configuration = configuration
        self.userAgent = userAgent
        self.backoff = backoff
    }

    public func repository(_ reference: RegistryReference, credential: RegistryCredential?) -> any ImageRegistry {
        OCIRegistryClient(
            reference: reference, credential: credential, configuration: configuration, userAgent: userAgent,
            backoff: backoff)
    }
}

// One repository, by the distribution spec 1.1's endpoints. A 401 from the registry's origin is answered once per
// request by its challenge: a bearer token from the token server it names (Docker's token authentication, and its
// OAuth 2 form for an identity token), or Basic.
actor OCIRegistryClient: ImageRegistry {
    static let attempts = 4
    static let errorBodyLimit = 64 << 10
    static let tokenLimit = 64 << 10
    static let manifestTypes = [
        OCIMediaType.imageManifest, OCIMediaType.imageIndex, OCIMediaType.dockerManifest,
        OCIMediaType.dockerManifestList,
    ]

    private let reference: RegistryReference
    private let credential: RegistryCredential?
    private let session: URLSession
    private let base: URL
    private let userAgent: String
    private let backoff: Duration
    private var authorization: String?

    init(
        reference: RegistryReference, credential: RegistryCredential?, configuration: URLSessionConfiguration,
        userAgent: String, backoff: Duration
    ) {
        self.reference = reference
        self.credential = credential
        self.userAgent = userAgent
        self.backoff = backoff
        // No credential store, cookies or cache: a login goes only as a request's own header, and a chunk is not kept.
        let configuration = configuration.copy() as? URLSessionConfiguration ?? .ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration)
        let scheme = reference.isLoopback ? "http" : "https"
        base = URL(string: "\(scheme)://\(reference.apiHost)") ?? URL(filePath: "/")
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    private var registry: String { reference.registry }

    private func url(_ parts: String...) -> URL {
        base.appending(path: "v2/\(reference.repository)/" + parts.joined(separator: "/"))
    }

    // MARK: - Blobs and manifests

    func hasBlob(_ digest: OCIDigest) async throws -> Bool {
        let (data, response) = try await send("HEAD", url("blobs", digest.description), limit: 0, idempotent: true)
        switch response.statusCode {
        case 200: return true
        case 404: return false
        default: throw failure(data, response)
        }
    }

    // A session that failed starts again with a new POST: its location may be gone.
    func upload(_ data: Data, digest: OCIDigest) async throws {
        var attempt = 1
        while true {
            do {
                try await uploadOnce(data, digest: digest)
                return
            } catch let error as ServiceError where attempt < Self.attempts && Self.isPassing(error) {
                try await wait(attempt)
                attempt += 1
            }
        }
    }

    private static func isPassing(_ error: ServiceError) -> Bool {
        switch error {
        case .imageTransfer(.registryFailed(_, let status, _)): status >= 500
        case .imageTransfer(.unreachable), .imageTransfer(.tooManyRequests): true
        default: false
        }
    }

    private func uploadOnce(_ data: Data, digest: OCIDigest) async throws {
        let (started, session) = try await send(
            "POST", url("blobs", "uploads", ""), limit: Self.errorBodyLimit, idempotent: false)
        guard session.statusCode == 202 else {
            throw failure(started, session, notFound: .notFound(reference: reference.description))
        }
        guard let location = session.value(forHTTPHeaderField: "Location"),
            let target = URL(string: location, relativeTo: session.url ?? base)?.absoluteURL,
            var components = URLComponents(url: target, resolvingAgainstBaseURL: true)
        else {
            throw ServiceError.imageTransfer(
                .registryFailed(registry: registry, status: session.statusCode, message: "the upload has no location"))
        }
        components.queryItems =
            (components.queryItems ?? []) + [URLQueryItem(name: "digest", value: digest.description)]
        guard let put = components.url else {
            throw ServiceError.imageTransfer(
                .registryFailed(registry: registry, status: session.statusCode, message: "the upload's location"))
        }
        try checkSecure(put)
        let (answer, response) = try await send(
            "PUT", put, headers: ["Content-Type": "application/octet-stream"], body: data,
            limit: Self.errorBodyLimit, idempotent: false)
        guard response.statusCode == 201 || response.statusCode == 204 else { throw failure(answer, response) }
        if let given = response.value(forHTTPHeaderField: "Docker-Content-Digest"), OCIDigest(given) != digest {
            throw ServiceError.imageTransfer(
                .digestMismatch(reference: reference.description, digest: digest.description))
        }
    }

    func putManifest(_ data: Data, mediaType: String, tag: String) async throws {
        let (answer, response) = try await send(
            "PUT", url("manifests", tag), headers: ["Content-Type": mediaType], body: data,
            limit: Self.errorBodyLimit, idempotent: true)
        guard response.statusCode == 201 || response.statusCode == 200 else {
            throw failure(answer, response, notFound: .notFound(reference: reference.description))
        }
        if let given = response.value(forHTTPHeaderField: "Docker-Content-Digest"),
            OCIDigest(given) != OCIDigest.of(data)
        {
            throw ServiceError.imageTransfer(
                .digestMismatch(reference: reference.description, digest: OCIDigest.of(data).description))
        }
    }

    func manifest(_ name: String, limit: Int) async throws -> FetchedManifest {
        let (data, response) = try await send(
            "GET", url("manifests", name), headers: ["Accept": Self.manifestTypes.joined(separator: ", ")],
            limit: limit, idempotent: true)
        guard response.statusCode == 200 else {
            throw failure(data, response, notFound: .notFound(reference: reference.description))
        }
        let fetched = FetchedManifest(data: data, mediaType: response.value(forHTTPHeaderField: "Content-Type"))
        if let given = response.value(forHTTPHeaderField: "Docker-Content-Digest"), OCIDigest(given) != fetched.digest {
            throw ServiceError.imageTransfer(.digestMismatch(reference: reference.description, digest: given))
        }
        return fetched
    }

    func blob(_ digest: OCIDigest, size: UInt64) async throws -> Data {
        let limit = Int(clamping: size)
        let (data, response) = try await send("GET", url("blobs", digest.description), limit: limit, idempotent: true)
        guard response.statusCode == 200 else {
            throw failure(
                data, response, notFound: .blobMissing(reference: reference.description, digest: digest.description))
        }
        guard UInt64(data.count) == size else {
            throw ServiceError.imageTransfer(
                .digestMismatch(reference: reference.description, digest: digest.description))
        }
        return data
    }

    // MARK: - Tags and referrers (ADR-0197)

    static let tagListLimit = 1 << 20
    static let indexLimit = MachineImageFormat.largestManifest
    static let referrerLimit = CosignSignature.largestReferrer
    static let mostPages = 16
    static let mostReferrerReads = CosignSignature.mostReferrers

    // end-8b, `?n=` with the `Link` header's next page, as long as it stays on the registry.
    func tags(limit: Int) async throws -> [String] {
        struct Page: Decodable {
            var tags: [String]?
        }
        var tags: [String] = []
        var next: URL? = url("tags", "list")
        var pages = 0
        while let page = next, tags.count < limit, pages < Self.mostPages {
            pages += 1
            var components = URLComponents(url: page, resolvingAgainstBaseURL: true)
            let items = components?.queryItems ?? []
            if !items.contains(where: { $0.name == "n" }) {
                components?.queryItems = items + [URLQueryItem(name: "n", value: String(limit - tags.count))]
            }
            let (data, response) = try await send(
                "GET", components?.url ?? page, limit: Self.tagListLimit, idempotent: true)
            guard response.statusCode == 200 else {
                throw failure(data, response, notFound: .notFound(reference: reference.description))
            }
            guard let decoded = try? JSONDecoder().decode(Page.self, from: data) else {
                throw ServiceError.imageTransfer(
                    .registryFailed(registry: registry, status: 200, message: "its tag list cannot be read"))
            }
            tags += (decoded.tags ?? []).filter(RegistryReference.isTag)
            next = nextPage(of: response, from: page)
        }
        return Array(tags.prefix(limit))
    }

    // end-12a with its `artifactType` filter; on a registry without the API, the referrers tag schema's index.
    func referrers(of digest: OCIDigest, artifactType: String) async throws -> [OCIDescriptor] {
        var components = URLComponents(url: url("referrers", digest.description), resolvingAgainstBaseURL: true)
        components?.queryItems = [URLQueryItem(name: "artifactType", value: artifactType)]
        var next = components?.url
        var found: [OCIDescriptor] = []
        var pages = 0
        while let page = next, pages < Self.mostPages {
            pages += 1
            let (data, response) = try await send(
                "GET", page, headers: ["Accept": OCIMediaType.imageIndex], limit: Self.indexLimit, idempotent: true)
            if pages == 1, [404, 405].contains(response.statusCode) {
                return try await taggedReferrers(of: digest, artifactType: artifactType)
            }
            guard response.statusCode == 200 else { throw failure(data, response) }
            found += try index(data).manifests
            next = nextPage(of: response, from: page)
        }
        return found.filter { $0.artifactType == artifactType }
    }

    // The referrers tag schema's `sha256-<hex>` index; an entry of another type is typed by the manifest it names.
    private func taggedReferrers(of digest: OCIDigest, artifactType: String) async throws -> [OCIDescriptor] {
        let (data, response) = try await send(
            "GET", url("manifests", "sha256-\(digest.hex)"),
            headers: ["Accept": [OCIMediaType.imageIndex, OCIMediaType.imageManifest].joined(separator: ", ")],
            limit: Self.indexLimit, idempotent: true)
        if response.statusCode == 404 { return [] }
        guard response.statusCode == 200 else { throw failure(data, response) }
        var found: [OCIDescriptor] = []
        var reads = 0
        for entry in try index(data).manifests {
            if entry.artifactType == artifactType {
                found.append(entry)
            } else if entry.size <= UInt64(Self.referrerLimit), reads < Self.mostReferrerReads {
                reads += 1
                if let referrer = try await referrer(entry, of: digest), referrer.artifactType == artifactType {
                    found.append(referrer)
                }
            }
        }
        return found
    }

    // The entry typed as end-12a types a referrer, nil when its manifest is gone or names another subject.
    private func referrer(_ entry: OCIDescriptor, of digest: OCIDigest) async throws -> OCIDescriptor? {
        let fetched: FetchedManifest
        do {
            fetched = try await manifest(entry.digest.description, limit: Self.referrerLimit)
        } catch ServiceError.imageTransfer(.notFound) {
            return nil
        }
        guard fetched.digest == entry.digest else {
            throw ServiceError.imageTransfer(
                .digestMismatch(reference: reference.description, digest: entry.digest.description))
        }
        guard let named = try? OCIManifest.decode(fetched.data), named.subject?.digest == digest else { return nil }
        return OCIDescriptor(
            mediaType: entry.mediaType, digest: entry.digest, size: UInt64(fetched.data.count),
            annotations: named.annotations,
            artifactType: named.artifactType.flatMap { $0.isEmpty ? nil : $0 } ?? named.config.mediaType)
    }

    private func index(_ data: Data) throws -> OCIIndex {
        guard let index = try? OCIIndex.decode(data) else {
            throw ServiceError.imageTransfer(
                .registryFailed(registry: registry, status: 200, message: "its index of referrers cannot be read"))
        }
        return index
    }

    // RFC 8288's `<...>; rel="next"`, resolved against the page and kept on the registry's origin.
    private func nextPage(of response: HTTPURLResponse, from page: URL) -> URL? {
        guard let link = response.value(forHTTPHeaderField: "Link") else { return nil }
        for value in link.split(separator: ",") {
            let parts = value.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let target = parts.first, target.hasPrefix("<"), target.hasSuffix(">"),
                parts.dropFirst().contains(where: { $0.replacingOccurrences(of: "\"", with: "") == "rel=next" }),
                let url = URL(string: String(target.dropFirst().dropLast()), relativeTo: page)?.absoluteURL,
                Self.sameOrigin(url, base)
            else { continue }
            return url
        }
        return nil
    }

    // MARK: - Requests

    // Idempotent requests are tried again after a connection that failed, a 429 or a 5xx.
    private func send(
        _ method: String, _ url: URL, headers: [String: String] = [:], body: Data? = nil, limit: Int,
        idempotent: Bool
    ) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        var challenged = false
        while true {
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.httpBody = body
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            for (field, value) in headers {
                request.setValue(value, forHTTPHeaderField: field)
            }
            if let authorization, Self.sameOrigin(url, base) {
                request.setValue(authorization, forHTTPHeaderField: "Authorization")
            }
            let answer: (Data, HTTPURLResponse)
            do {
                answer = try await RegistryExchange(limit: limit, errorLimit: Self.errorBodyLimit, origin: url)
                    .run(request, in: session)
            } catch let error as ServiceError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                attempt += 1
                guard idempotent, attempt < Self.attempts else {
                    throw ServiceError.imageTransfer(.unreachable(registry: registry, reason: Self.reason(error)))
                }
                try await wait(attempt)
                continue
            }
            let status = answer.1.statusCode
            if status == 401, !challenged {
                challenged = true
                try await authorize(answering: answer.1)
            } else if status == 429 || (500...599).contains(status), idempotent, attempt + 1 < Self.attempts {
                attempt += 1
                try await wait(attempt)
            } else {
                return answer
            }
        }
    }

    private func wait(_ attempt: Int) async throws {
        try await Task.sleep(for: backoff * (1 << min(attempt - 1, 4)))
    }

    private static func reason(_ error: any Error) -> String {
        (error as? URLError)?.localizedDescription ?? String(describing: error)
    }

    private func failure(
        _ data: Data, _ response: HTTPURLResponse, notFound: ImageTransferProblem? = nil
    ) -> ServiceError {
        switch response.statusCode {
        case 401: .imageTransfer(.unauthorized(registry: registry, hadCredential: credential != nil))
        case 403: .imageTransfer(.denied(registry: registry, reference: reference.description))
        case 404 where notFound != nil: .imageTransfer(notFound ?? .notFound(reference: reference.description))
        case 429: .imageTransfer(.tooManyRequests(registry: registry))
        default:
            .imageTransfer(
                .registryFailed(registry: registry, status: response.statusCode, message: Self.message(in: data)))
        }
    }

    // The distribution spec's error body: `{"errors": [{"code", "message"}]}`.
    static func message(in data: Data) -> String {
        struct Body: Decodable {
            struct Entry: Decodable {
                var code: String?
                var message: String?
            }
            var errors: [Entry]
        }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else { return "" }
        let text = body.errors.prefix(4).map { entry in
            [entry.code, entry.message].compactMap(\.self).joined(separator: ": ")
        }.joined(separator: "; ")
        return String(text.prefix(512))
    }

    // MARK: - Authentication

    private func authorize(answering response: HTTPURLResponse) async throws {
        // A host the registry redirected to may name any realm, so its 401 is a refusal.
        guard let answered = response.url, Self.sameOrigin(answered, base) else {
            throw ServiceError.imageTransfer(.unauthorized(registry: registry, hadCredential: credential != nil))
        }
        let challenges = Self.challenges(in: response.value(forHTTPHeaderField: "WWW-Authenticate") ?? "")
        if let bearer = challenges.first(where: { $0.scheme == "bearer" }), let realm = bearer.parameters["realm"] {
            authorization = "Bearer " + (try await token(realm: realm, parameters: bearer.parameters))
            return
        }
        if challenges.contains(where: { $0.scheme == "basic" }), let credential {
            authorization = "Basic " + Data("\(credential.username):\(credential.secret)".utf8).base64EncodedString()
            return
        }
        throw ServiceError.imageTransfer(.unauthorized(registry: registry, hadCredential: credential != nil))
    }

    // An identity token goes as a refresh token in a POST; a user and password, or none, as Basic on a GET.
    private func token(realm: String, parameters: [String: String]) async throws -> String {
        guard let url = URL(string: realm), var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else {
            throw ServiceError.imageTransfer(
                .registryFailed(registry: registry, status: 401, message: "its token server is not a URL"))
        }
        try checkSecure(url)
        var request: URLRequest
        if let credential, credential.isIdentityToken {
            request = URLRequest(url: url)
            request.httpMethod = "POST"
            var form = URLComponents()
            form.queryItems =
                [
                    URLQueryItem(name: "grant_type", value: "refresh_token"),
                    URLQueryItem(name: "refresh_token", value: credential.secret),
                    URLQueryItem(name: "client_id", value: userAgent),
                ]
                + ["service", "scope"].compactMap { key in parameters[key].map { URLQueryItem(name: key, value: $0) } }
            request.httpBody = Data((form.percentEncodedQuery ?? "").utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        } else {
            components.queryItems =
                (components.queryItems ?? [])
                + ["service", "scope"].compactMap { key in parameters[key].map { URLQueryItem(name: key, value: $0) } }
            request = URLRequest(url: components.url ?? url)
            if let credential {
                request.setValue(
                    "Basic " + Data("\(credential.username):\(credential.secret)".utf8).base64EncodedString(),
                    forHTTPHeaderField: "Authorization")
            }
        }
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await RegistryExchange(
                limit: Self.tokenLimit, errorLimit: Self.errorBodyLimit, origin: url
            )
            .run(request, in: session)
        } catch let error as ServiceError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ServiceError.imageTransfer(.unreachable(registry: registry, reason: Self.reason(error)))
        }
        guard response.statusCode == 200 else {
            if [401, 403].contains(response.statusCode) {
                throw ServiceError.imageTransfer(.unauthorized(registry: registry, hadCredential: credential != nil))
            }
            throw failure(data, response)
        }
        struct Answer: Decodable {
            var token: String?
            var accessToken: String?

            enum CodingKeys: String, CodingKey {
                case token
                case accessToken = "access_token"
            }
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data),
            let token = answer.token ?? answer.accessToken, !token.isEmpty,
            token.utf8.allSatisfy({ (0x21...0x7E).contains($0) })
        else {
            throw ServiceError.imageTransfer(
                .registryFailed(registry: registry, status: 200, message: "its token server gave no token"))
        }
        return token
    }

    // A credential goes in the clear only to this Mac.
    private func checkSecure(_ url: URL) throws {
        let scheme = url.scheme?.lowercased()
        if scheme == "https" { return }
        if scheme == "http", let host = url.host(), Self.isLoopback(host) { return }
        throw ServiceError.imageTransfer(.insecure(registry: registry, url: url.absoluteString))
    }

    static func isLoopback(_ host: String) -> Bool {
        RegistryReference(registry: host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host, repository: "x")
            .isLoopback
    }

    static func sameOrigin(_ url: URL, _ other: URL) -> Bool {
        url.scheme?.lowercased() == other.scheme?.lowercased() && url.host()?.lowercased() == other.host()?.lowercased()
            && url.port == other.port
    }

    struct Challenge: Hashable {
        var scheme: String
        var parameters: [String: String]
    }

    // RFC 9110 11.6.1: challenges of a scheme and auth-params, which a header may hold more than one of.
    static func challenges(in header: String) -> [Challenge] {
        var challenges: [Challenge] = []
        var scanner = Substring(header)
        func skipSpaces() {
            scanner = scanner.drop { $0 == " " || $0 == "\t" || $0 == "," }
        }
        func token() -> String {
            let token = scanner.prefix { !" \t,=\"".contains($0) }
            scanner = scanner.dropFirst(token.count)
            return String(token)
        }
        while true {
            skipSpaces()
            let scheme = token()
            guard !scheme.isEmpty else { break }
            var parameters: [String: String] = [:]
            while true {
                let saved = scanner
                skipSpaces()
                let name = token()
                guard !name.isEmpty, scanner.first == "=" else {
                    scanner = saved
                    break
                }
                scanner = scanner.dropFirst()
                var value = ""
                if scanner.first == "\"" {
                    scanner = scanner.dropFirst()
                    while let character = scanner.first, character != "\"" {
                        scanner = scanner.dropFirst()
                        if character == "\\", let escaped = scanner.first {
                            value.append(escaped)
                            scanner = scanner.dropFirst()
                        } else {
                            value.append(character)
                        }
                    }
                    scanner = scanner.dropFirst()
                } else {
                    value = token()
                }
                parameters[name.lowercased()] = value
            }
            challenges.append(Challenge(scheme: scheme.lowercased(), parameters: parameters))
        }
        return challenges
    }
}

// One request and its answer, the body read up to a limit. A redirect keeps the Authorization field only on the same
// origin and never goes from HTTPS to plain HTTP away from this Mac.
private final class RegistryExchange: NSObject, URLSessionDataDelegate, Sendable {
    private struct State {
        var body = Data()
        var response: HTTPURLResponse?
        var failure: (any Error)?
        var task: URLSessionDataTask?
        var isCancelled = false
        var continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>?
    }

    private let limit: Int
    private let errorLimit: Int
    private let origin: URL
    private let state = Mutex(State())

    init(limit: Int, errorLimit: Int, origin: URL) {
        self.limit = limit
        self.errorLimit = errorLimit
        self.origin = origin
    }

    func run(_ request: URLRequest, in session: URLSession) async throws -> (Data, HTTPURLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                task.delegate = self
                let starts = state.withLock { state in
                    guard !state.isCancelled else { return false }
                    state.continuation = continuation
                    state.task = task
                    return true
                }
                if starts {
                    task.resume()
                } else {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let task = state.withLock { state in
                state.isCancelled = true
                return state.task
            }
            task?.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let target = request.url else {
            completionHandler(nil)
            return
        }
        let scheme = target.scheme?.lowercased()
        let secure =
            scheme == "https"
            || (scheme == "http" && target.host().map(OCIRegistryClient.isLoopback) == true
                && origin.scheme?.lowercased() == "http")
        guard secure else {
            state.withLock {
                $0.failure = ServiceError.imageTransfer(
                    .insecure(registry: origin.host() ?? "", url: target.absoluteString))
            }
            task.cancel()
            completionHandler(nil)
            return
        }
        var redirected = request
        if !OCIRegistryClient.sameOrigin(target, origin) {
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(redirected)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            state.withLock { $0.failure = URLError(.badServerResponse) }
            completionHandler(.cancel)
            return
        }
        let bound = (200..<300).contains(http.statusCode) ? limit : errorLimit
        let tooLarge = dataTask.originalRequest?.httpMethod != "HEAD" && http.expectedContentLength > Int64(bound)
        state.withLock { state in
            state.response = http
            if tooLarge {
                state.failure = ServiceError.imageTransfer(
                    .registryFailed(
                        registry: origin.host() ?? "", status: http.statusCode,
                        message: "it sent more than \(bound) bytes"))
            }
        }
        completionHandler(tooLarge ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let overflows = state.withLock { state -> Bool in
            guard state.failure == nil else { return false }
            let success = state.response.map { (200..<300).contains($0.statusCode) } ?? false
            let bound = success ? limit : errorLimit
            guard state.body.count + data.count <= bound else {
                state.failure = ServiceError.imageTransfer(
                    .registryFailed(
                        registry: origin.host() ?? "", status: state.response?.statusCode ?? 0,
                        message: "it sent more than \(bound) bytes"))
                return true
            }
            state.body.append(data)
            return false
        }
        if overflows {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let (continuation, outcome) = state.withLock { state in
            let continuation = state.continuation
            state.continuation = nil
            return (continuation, Self.outcome(of: state, error: error))
        }
        continuation?.resume(with: outcome)
    }

    private static func outcome(of state: State, error: (any Error)?) -> Result<(Data, HTTPURLResponse), any Error> {
        if state.isCancelled { return .failure(CancellationError()) }
        if let failure = state.failure { return .failure(failure) }
        if let error { return .failure(error) }
        guard let response = state.response else { return .failure(URLError(.badServerResponse)) }
        return .success((state.body, response))
    }
}
