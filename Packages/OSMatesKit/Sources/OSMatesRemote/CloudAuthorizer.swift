import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The authorization endpoint on the tailnet page: a signed-in passkey's browser brings a client's request, the page
// shows who asks and where its code goes, and the Mac gives the last word (ADR-0194). A problem with the client or its
// redirect URI is shown and never redirected (RFC 6749 section 4.1.2.1); any later one goes back to the client with
// the issuer (RFC 9207).
public actor CloudAuthorizer {
    // What the page shows before the person continues.
    public struct Ask: Hashable, Sendable, Encodable {
        public var request: String
        public var client: String
        public var redirectHost: String
        public var documentHost: String?
        public var localhostOnly: Bool
    }

    public enum Step: Hashable, Sendable {
        case ask(Ask)
        // The client's redirect, with a code or an error.
        case redirect(String)
        // Shown on the page: the client or its redirect URI isn't one to send anything to.
        case refused(String)
        // The Mac hasn't answered yet: the page asks again.
        case waiting
    }

    // A Continue the Mac answers, which the page polls for, since a browser's request doesn't wait minutes.
    struct Answering {
        let passkey: RemoteDeviceID
        var step: Step?
    }

    struct Pending {
        let passkey: RemoteDeviceID
        let client: CloudClientFacts
        let redirectURI: String
        let redirectGiven: Bool
        let checked: OAuthAuthorization.Checked
        let state: String?
        let until: ContinuousClock.Instant
    }

    static let maximumPending = 16
    // A metadata document is fetched again after this.
    static let documentKept: Duration = .seconds(5 * 60)

    private let site: TailnetName
    private let service: any CloudClientHelperService
    private let documents: any ClientDocumentSource
    private let enabled: @Sendable () async -> Bool
    private let clock: @Sendable () -> ContinuousClock.Instant
    private var pending: [String: Pending] = [:]
    private var answering: [String: Answering] = [:]
    private var fetched: [String: (data: Data, until: ContinuousClock.Instant)] = [:]

    public init(
        site: TailnetName, service: any CloudClientHelperService, documents: any ClientDocumentSource,
        enabled: @escaping @Sendable () async -> Bool,
        clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.site = site
        self.service = service
        self.documents = documents
        self.enabled = enabled
        self.clock = clock
    }

    var issuer: String { CloudListener.issuer(site) }

    public func begin(query: String, as passkey: RemoteDeviceID) async -> Step {
        guard await enabled() else { return .refused("Cloud Clients are off on this Mac.") }
        let authorization: OAuthAuthorization
        do {
            authorization = try OAuthAuthorization(query: query)
        } catch {
            return .refused(error.reason)
        }
        let registration: CloudRegistration
        var documentHost: String?
        if CloudClientRecord.isID(authorization.clientID) {
            guard let client = try? await service.cloudClient(authorization.clientID) else {
                return .refused("This Mac doesn't know the client. Add the connector again in the client.")
            }
            registration = CloudRegistration(
                name: client.name, redirectURIs: client.redirectURIs, authMethod: client.authMethod)
        } else if ClientMetadataDocument.isDocumentURL(authorization.clientID) {
            let data: Data
            do {
                data = try await document(authorization.clientID)
            } catch {
                return .refused("The client's metadata document couldn't be read from its address.")
            }
            switch ClientMetadataDocument.client(data, url: authorization.clientID) {
            case .failure(let error): return .refused(error.reason)
            case .success(let found): registration = found
            }
            documentHost = URLComponents(string: authorization.clientID)?.host?.lowercased()
        } else {
            return .refused("The client_id isn't one this Mac takes.")
        }
        guard let redirect = authorization.redirect(among: registration.redirectURIs),
            let redirectHost = OAuthRedirect.host(of: redirect)
        else { return .refused("The redirect URI isn't one the client registered.") }
        let checked: OAuthAuthorization.Checked
        switch authorization.check(resource: CloudListener.resource(site)) {
        case .failure(let error):
            return .redirect(
                OAuthAuthorization.answer(redirect, error: error, state: authorization.state, issuer: issuer))
        case .success(let ok): checked = ok
        }
        let facts = CloudClientFacts(
            clientID: authorization.clientID, name: registration.name, redirectHost: redirectHost,
            documentHost: documentHost,
            localhostOnly: registration.redirectURIs.allSatisfy(OAuthRedirect.isLoopback))
        let now = clock()
        pending = pending.filter { $0.value.until > now }
        if pending.count >= Self.maximumPending, let oldest = pending.min(by: { $0.value.until < $1.value.until }) {
            pending[oldest.key] = nil
        }
        let id = PasskeyInvite.makeCode()
        pending[id] = Pending(
            passkey: passkey, client: facts, redirectURI: redirect, redirectGiven: authorization.redirectURI != nil,
            checked: checked, state: authorization.state, until: now + CloudListener.requestLifetime)
        return .ask(
            Ask(
                request: id, client: facts.name, redirectHost: facts.redirectHost, documentHost: facts.documentHost,
                localhostOnly: facts.localhostOnly))
    }

    // Continue asks the Mac and waits for its answer, which `poll` gives; Don't Allow on either side sends the client
    // access_denied.
    public func answer(_ id: String, allow: Bool, profile: AgentProfile, as passkey: RemoteDeviceID) async -> Step {
        guard let request = pending[id], request.passkey == passkey, request.until > clock() else {
            return .refused("This request has expired. Start again from the client.")
        }
        pending[id] = nil
        guard allow else { return await consent(request, allow: false, profile: profile, as: passkey) }
        if answering.count >= Self.maximumPending, let done = answering.first(where: { $0.value.step != nil }) {
            answering[done.key] = nil
        }
        answering[id] = Answering(passkey: passkey)
        Task {
            let step = await self.consent(request, allow: true, profile: profile, as: passkey)
            self.answered(id, step)
        }
        return .waiting
    }

    // The Mac's answer once, to the passkey that asked.
    public func poll(_ id: String, as passkey: RemoteDeviceID) -> Step {
        guard let found = answering[id], found.passkey == passkey else {
            return .refused("This request has expired. Start again from the client.")
        }
        guard let step = found.step else { return .waiting }
        answering[id] = nil
        return step
    }

    private func answered(_ id: String, _ step: Step) {
        answering[id]?.step = step
    }

    private func consent(_ request: Pending, allow: Bool, profile: AgentProfile, as passkey: RemoteDeviceID) async
        -> Step
    {
        let denied = { (reason: String) -> Step in
            .redirect(
                OAuthAuthorization.answer(
                    request.redirectURI, error: OAuthError(.accessDenied, reason), state: request.state,
                    issuer: self.issuer))
        }
        guard allow else { return denied("The person didn't allow the client.") }
        do {
            let code = try await service.requestCloudConsent(
                CloudConsentRequest(
                    client: request.client, redirectURI: request.redirectURI, redirectGiven: request.redirectGiven,
                    challenge: request.checked.challenge, resource: request.checked.resource,
                    scope: request.checked.scope, profile: profile, passkey: passkey))
            return .redirect(
                OAuthAuthorization.answer(request.redirectURI, code: code, state: request.state, issuer: issuer))
        } catch ServiceError.deviceNotAllowed {
            return denied("The client wasn't allowed on the Mac.")
        } catch {
            return .refused(CloudEndpoint.message(error))
        }
    }

    private func document(_ url: String) async throws -> Data {
        let now = clock()
        fetched = fetched.filter { $0.value.until > now }
        if let kept = fetched[url] { return kept.data }
        let data = try await documents.document(url)
        if fetched.count < Self.maximumPending {
            fetched[url] = (data, now + Self.documentKept)
        }
        return data
    }
}

// URLSession without cookies, caches or redirects, to a name whose every address is on the internet: a client's URL
// can't aim this Mac at its own loopback, its networks, the tailnet or a machine (ADR-0194, the client ID metadata
// document draft's section 6.5).
public final class URLSessionClientDocuments: NSObject, ClientDocumentSource, URLSessionTaskDelegate, Sendable {
    private let session: URLSession

    public override init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        session = URLSession(configuration: configuration)
        super.init()
    }

    public struct Refused: Error, Hashable, Sendable {
        public var reason: String
    }

    public func document(_ url: String) async throws -> Data {
        guard ClientMetadataDocument.isDocumentURL(url), let target = URL(string: url), let host = target.host()
        else { throw Refused(reason: "not a metadata document's URL") }
        let addresses = await Self.addresses(of: host)
        guard !addresses.isEmpty, addresses.allSatisfy(Self.isPublic) else {
            throw Refused(reason: "the name doesn't resolve to the internet alone")
        }
        var request = URLRequest(url: target)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request, delegate: self)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw Refused(reason: "the address didn't answer with the document")
        }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            guard data.count <= ClientMetadataDocument.maximumSize else {
                throw Refused(reason: "the document is too large")
            }
        }
        return data
    }

    public func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }

    static func isPublic(_ address: OSMatesDomain.IPAddress) -> Bool {
        guard address.isGloballyReachable else { return false }
        switch address {
        case .ipv4(let v4): return !(224...239).contains(v4.octets[0])
        case .ipv6(let v6): return !v6.isMulticast
        }
    }

    // getaddrinfo off Swift's threads, which it would block.
    static func addresses(of host: String) async -> [OSMatesDomain.IPAddress] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo()
                hints.ai_socktype = SOCK_STREAM
                var results: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(host, "443", &hints, &results) == 0 else {
                    continuation.resume(returning: [])
                    return
                }
                defer { freeaddrinfo(results) }
                var found: [OSMatesDomain.IPAddress] = []
                var next = results
                while let entry = next {
                    var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(
                        entry.pointee.ai_addr, entry.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0,
                        NI_NUMERICHOST) == 0
                    {
                        let text = String(
                            decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                        if let address = OSMatesDomain.IPAddress(text.split(separator: "%").first ?? "") {
                            found.append(address)
                        }
                    }
                    next = entry.pointee.ai_next
                }
                continuation.resume(returning: found)
            }
        }
    }
}
