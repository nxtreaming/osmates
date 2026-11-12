import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The browser's pages and `/v1/web/*` at one tailnet name, without sockets; a passkey is a device (ADR-0174).
public final class WebEndpoint: RemoteEndpoint, Sendable {
    public let site: TailnetName
    private let macName: String
    let requests: any RemoteDeviceRequests
    private let service: any RemotePasskeyHelperService
    private let sessions: WebSessions
    private let signer: (any PushSigner)?
    // A machine's view: the worker's socket osmatesd hands over, read and written as view messages.
    private let views: (any RemoteViewOpener)?
    private let viewChannel: (@Sendable (FileHandle) -> any ViewChannel)?
    private let activity: @Sendable () -> Void
    private let unauthenticated: RateLimit
    // Each passkey's control requests under way, one at a time for a machine and kind.
    let underWay = Mutex<[RemoteDeviceID: EventRequestsUnderWay]>([:])
    // A control request whose answer takes longer goes as a stream, so the browser's wait never times out.
    let answerWait: Duration
    // The authorization endpoint for cloud clients (ADR-0194).
    private let authorizer: CloudAuthorizer?

    public init(
        site: TailnetName, macName: String, requests: any RemoteDeviceRequests,
        service: any RemotePasskeyHelperService, sessions: WebSessions, signer: (any PushSigner)?,
        views: (any RemoteViewOpener)? = nil, viewChannel: (@Sendable (FileHandle) -> any ViewChannel)? = nil,
        authorizer: CloudAuthorizer? = nil, activity: @escaping @Sendable () -> Void = {},
        clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }, answerWait: Duration = .seconds(10)
    ) {
        self.site = site
        self.macName = macName
        self.requests = requests
        self.service = service
        self.sessions = sessions
        self.signer = signer
        self.views = viewChannel == nil ? nil : views
        self.viewChannel = views == nil ? nil : viewChannel
        self.activity = activity
        self.answerWait = answerWait
        self.authorizer = authorizer
        unauthenticated = RateLimit(perSecond: TailnetListener.unauthenticatedPerSecond, clock: clock)
    }

    var origin: String { TailnetListener.origin(site) }

    // MARK: - Before the body

    public func screen(_ head: HTTPHead) -> HTTPAnswer? {
        guard head.values("Host").count == 1, head.value("Host")?.lowercased() == TailnetListener.host(site) else {
            return Self.error(421, "This page is served at \(TailnetListener.host(site)) only.")
        }
        guard head.method == "GET" || head.method == "POST" else { return Self.error(405, "Not a method this takes.") }
        if head.method == "POST" {
            guard head.values("Origin") == [origin] else { return Self.error(403, "Not this page's origin.") }
            guard head.value("Content-Type")?.lowercased().hasPrefix("application/json") == true else {
                return Self.error(415, "A request's body is JSON.")
            }
            if let length = head.value("Content-Length").flatMap(Int.init), length > TailnetListener.maximumBody {
                return Self.error(413, "The request is too large.")
            }
        } else if let origin = head.value("Origin"), origin != self.origin {
            return Self.error(403, "Not this page's origin.")
        }
        return nil
    }

    // MARK: - Routes

    public func respond(to head: HTTPHead, body: Data, peer: String) async -> HTTPReply {
        guard head.method == "POST", Self.controlPaths.contains(head.path) else {
            return .answer(await answer(head, body: body))
        }
        return streamed(head, body: body)
    }

    // A request without a live session counts against the limit, whatever cookie it sends.
    func answer(_ head: HTTPHead, body: Data) async -> HTTPAnswer {
        let path = head.path
        let cookie = Self.cookie(in: head)
        let signedIn = await sessions.session(cookie)
        guard signedIn != nil || unauthenticated.admit() else { return Self.error(429, "Too many requests.") }
        if head.method == "GET", let page = WebPages.page(path, site: site) {
            return page
        }
        switch (head.method, path) {
        case ("POST", "/v1/web/passkeys/options"): return await passkeyOptions(body)
        case ("POST", "/v1/web/passkeys"): return await addPasskey(body)
        case ("POST", "/v1/web/session/options"): return await signInOptions()
        case ("POST", "/v1/web/session"): return await signIn(body)
        case ("GET", "/v1/web/me"):
            return Self.json(
                Me(
                    signedIn: signedIn != nil, mac: macName, push: signer != nil, view: views != nil,
                    cloud: authorizer != nil))
        default: break
        }
        guard let passkey = signedIn else { return Self.error(401, "Sign in with your passkey.") }
        activity()
        switch (head.method, path) {
        case ("POST", "/v1/web/session/end"):
            await sessions.end(cookie)
            return Self.json(["signedIn": false], cookie: "")
        case ("GET", "/v1/web/machines"): return await machines(as: passkey)
        case ("GET", "/v1/web/questions"): return await questions(as: passkey)
        case ("GET", "/v1/web/push"): return pushKey()
        case ("POST", "/v1/web/push"): return await subscribe(body, as: passkey)
        case ("POST", "/v1/web/push/remove"): return await unsubscribe(body, as: passkey)
        case ("GET", Self.viewPath): return viewRefusal(head)
        case ("POST", _) where Self.controlPaths.contains(path): return await perform(path, body, as: passkey)
        case ("POST", "/v1/web/oauth/request"): return await authorizationRequest(body, as: passkey)
        case ("POST", "/v1/web/oauth/answer"): return await authorizationAnswer(body, as: passkey)
        case ("POST", "/v1/web/oauth/poll"): return await authorizationPoll(body, as: passkey)
        case ("POST", _) where path.hasPrefix("/v1/web/questions/"):
            return await answerQuestion(String(path.dropFirst("/v1/web/questions/".count)), body, as: passkey)
        default:
            return Self.error(404, "Nothing is here.")
        }
    }

    // The page knows whether it is signed in, and what this Mac offers.
    struct Me: Encodable {
        var signedIn: Bool
        var mac: String
        var push: Bool
        var view: Bool
        var cloud: Bool
    }

    // MARK: Cloud clients

    struct QueryBody: Decodable {
        var query: String
    }

    struct ConsentBody: Decodable {
        var request: String
        var allow: Bool
        var profile: String?
    }

    struct StepAnswer: Encodable {
        var ask: CloudAuthorizer.Ask?
        var redirect: String?
        var waiting: Bool?
    }

    struct RequestBody: Decodable {
        var request: String
    }

    // The client's query as the page found it after `?`, for the signed-in passkey.
    private func authorizationRequest(_ body: Data, as passkey: RemoteDeviceID) async -> HTTPAnswer {
        guard let authorizer else { return Self.error(503, "This Mac serves no cloud clients.") }
        guard let request = Self.decode(QueryBody.self, body), request.query.utf8.count <= OAuthForm.maximumLength
        else { return Self.error(400, "That isn't a client's request.") }
        return Self.answer(await authorizer.begin(query: request.query, as: passkey))
    }

    // The page's Continue or Don't Allow; the Mac's answer to a Continue comes by polling.
    private func authorizationAnswer(_ body: Data, as passkey: RemoteDeviceID) async -> HTTPAnswer {
        guard let authorizer else { return Self.error(503, "This Mac serves no cloud clients.") }
        guard let request = Self.decode(ConsentBody.self, body),
            let profile = AgentProfile(rawValue: request.profile ?? AgentProfile.operator.rawValue)
        else { return Self.error(400, "That isn't an answer to a client's request.") }
        return Self.answer(
            await authorizer.answer(request.request, allow: request.allow, profile: profile, as: passkey))
    }

    // Until the Mac answers a Continue.
    private func authorizationPoll(_ body: Data, as passkey: RemoteDeviceID) async -> HTTPAnswer {
        guard let authorizer else { return Self.error(503, "This Mac serves no cloud clients.") }
        guard let request = Self.decode(RequestBody.self, body) else {
            return Self.error(400, "That isn't a client's request.")
        }
        return Self.answer(await authorizer.poll(request.request, as: passkey))
    }

    static func answer(_ step: CloudAuthorizer.Step) -> HTTPAnswer {
        switch step {
        case .ask(let ask): json(StepAnswer(ask: ask))
        case .redirect(let url): json(StepAnswer(redirect: url))
        case .waiting: json(StepAnswer(waiting: true))
        case .refused(let reason): error(400, reason)
        }
    }

    // MARK: Passkeys

    struct CodeBody: Decodable {
        var code: String
    }

    // PublicKeyCredentialCreationOptions in their JSON form: ES256, a platform authenticator, the person verified.
    private func passkeyOptions(_ body: Data) async -> HTTPAnswer {
        guard let request = Self.decode(CodeBody.self, body), PasskeyInvite.isCode(request.code) else {
            return Self.error(400, "This link isn't one that adds a passkey.")
        }
        let (ticket, challenge, user) = await sessions.challenge(for: request.code)
        return Self.json(
            CreationOptions(
                ticket: ticket,
                publicKey: .init(
                    rp: .init(id: site.rawValue, name: "OSMates on \(macName)"),
                    user: .init(
                        id: Base64URL.encode(user ?? Data()), name: "OSMates on \(macName)",
                        displayName: "OSMates on \(macName)"),
                    challenge: Base64URL.encode(challenge),
                    pubKeyCredParams: [.init(type: "public-key", alg: WebAuthn.es256)],
                    timeout: 120_000,
                    authenticatorSelection: .init(
                        authenticatorAttachment: "platform", residentKey: "preferred", userVerification: "required"),
                    attestation: "none")))
    }

    struct CreationOptions: Encodable {
        struct PublicKey: Encodable {
            struct RP: Encodable {
                var id: String
                var name: String
            }
            struct User: Encodable {
                var id: String
                var name: String
                var displayName: String
            }
            struct Parameter: Encodable {
                var type: String
                var alg: Int
            }
            struct Selection: Encodable {
                var authenticatorAttachment: String
                var residentKey: String
                var userVerification: String
            }
            var rp: RP
            var user: User
            var challenge: String
            var pubKeyCredParams: [Parameter]
            var timeout: Int
            var authenticatorSelection: Selection
            var attestation: String
        }
        var ticket: String
        var publicKey: PublicKey
    }

    struct Registration: Decodable {
        var ticket: String
        var code: String
        var name: String
        var credential: String
        var clientData: String
        var authenticatorData: String
        var publicKey: String
    }

    // Checked here against the challenge, then once more by osmatesd against the link it made; the browser is signed
    // in with the passkey it just made.
    private func addPasskey(_ body: Data) async -> HTTPAnswer {
        guard let request = Self.decode(Registration.self, body), PasskeyInvite.isCode(request.code),
            let credential = Base64URL.decode(request.credential),
            let clientData = Base64URL.decode(request.clientData),
            let authenticatorData = Base64URL.decode(request.authenticatorData),
            let publicKey = Base64URL.decode(request.publicKey)
        else { return Self.error(400, "The browser's answer isn't a passkey this Mac takes.") }
        guard let challenge = await sessions.take(request.ticket, code: request.code) else {
            return Self.error(409, "The request to add a passkey has expired. Open the link again.")
        }
        let count: UInt32
        do {
            count = try WebAuthn.checkRegistration(
                clientData: clientData, authenticatorData: authenticatorData, publicKey: publicKey,
                credential: credential, challenge: challenge, site: site, origin: origin)
        } catch {
            return Self.error(400, Self.reason(error))
        }
        do {
            let added = try await service.registerPasskey(
                PasskeyRegistration(
                    code: request.code, name: request.name, site: site, credential: credential, publicKey: publicKey,
                    signCount: count))
            // osmatesd's next state carries it too; the session needs it now.
            await sessions.admit(
                TailnetPasskey(
                    Passkey(
                        id: added.id, name: added.name, site: site, credential: credential, publicKey: publicKey,
                        signCount: count, addedAt: .now)))
            let cookie = await sessions.open(added.id)
            return Self.json(["signedIn": true], cookie: cookie)
        } catch {
            return Self.error(403, Self.message(error))
        }
    }

    // No credential is listed: the passkeys are discoverable, and a tailnet peer learns none of their ids.
    private func signInOptions() async -> HTTPAnswer {
        let (ticket, challenge, _) = await sessions.challenge()
        return Self.json(
            RequestOptions(
                ticket: ticket,
                publicKey: .init(
                    challenge: Base64URL.encode(challenge), rpId: site.rawValue, timeout: 120_000,
                    userVerification: "required")))
    }

    struct RequestOptions: Encodable {
        struct PublicKey: Encodable {
            var challenge: String
            var rpId: String
            var timeout: Int
            var userVerification: String
        }
        var ticket: String
        var publicKey: PublicKey
    }

    struct Assertion: Decodable {
        var ticket: String
        var credential: String
        var clientData: String
        var authenticatorData: String
        var signature: String
    }

    private func signIn(_ body: Data) async -> HTTPAnswer {
        guard let request = Self.decode(Assertion.self, body), let credential = Base64URL.decode(request.credential),
            let clientData = Base64URL.decode(request.clientData),
            let authenticatorData = Base64URL.decode(request.authenticatorData),
            let signature = Base64URL.decode(request.signature)
        else { return Self.error(400, "The browser's answer isn't a passkey's.") }
        guard let challenge = await sessions.take(request.ticket) else {
            return Self.error(409, "The sign-in has expired. Try again.")
        }
        guard let passkey = await sessions.passkey(credential: credential) else {
            return Self.error(403, "This passkey isn't one this Mac knows. Add it from Settings > Remote.")
        }
        let count: UInt32
        do {
            count = try WebAuthn.checkAssertion(
                clientData: clientData, authenticatorData: authenticatorData, signature: signature,
                publicKey: passkey.publicKey, challenge: challenge, site: site, origin: origin,
                signCount: passkey.signCount)
        } catch {
            return Self.error(403, Self.reason(error))
        }
        do {
            _ = try await service.passkeySignedIn(passkey.id, signCount: count)
        } catch {
            return Self.error(403, Self.message(error))
        }
        activity()
        let cookie = await sessions.open(passkey.id)
        return Self.json(["signedIn": true], cookie: cookie)
    }

    // MARK: The person's machines and questions

    private func machines(as passkey: RemoteDeviceID) async -> HTTPAnswer {
        do {
            let listed = try await requests.machines(as: passkey)
            return Self.json(listed.map(WebMachine.init))
        } catch {
            return Self.error(503, Self.message(error))
        }
    }

    private func questions(as passkey: RemoteDeviceID) async -> HTTPAnswer {
        do {
            let all = try await requests.questions(as: passkey, after: nil, waiting: .zero)
            return Self.json(
                all.filter { $0.state == .pending }.sorted { $0.sequence < $1.sequence }.map(WebQuestion.init))
        } catch {
            return Self.error(503, Self.message(error))
        }
    }

    struct AnswerBody: Decodable {
        var allow: Bool
        var duration: GrantDuration?
    }

    // Allow grants what the question asks, for the time chosen among those it offers; Don't Allow refuses it all.
    private func answerQuestion(_ name: String, _ body: Data, as passkey: RemoteDeviceID) async -> HTTPAnswer {
        guard let id = ApprovalID(name), let request = Self.decode(AnswerBody.self, body) else {
            return Self.error(400, "That isn't a question's answer.")
        }
        do {
            let all = try await requests.questions(as: passkey, after: nil, waiting: .zero)
            guard let question = all.first(where: { $0.id == id }), question.state == .pending else {
                return Self.error(404, "This question was answered or has expired.")
            }
            let answer: ApprovalAnswer
            if request.allow {
                if let duration = request.duration, !question.durations.contains(duration) {
                    return Self.error(400, "This question doesn't offer that time.")
                }
                let scopes: Set<AgentScope> = if case .grant(let grant) = question.subject { grant.needed } else { [] }
                answer = question.allowing(scopes: scopes, duration: request.duration ?? question.durations.first)
            } else {
                answer = .deny
            }
            try await requests.answer(id, with: answer, as: passkey)
            return Self.json(["answered": true])
        } catch {
            return Self.error(409, Self.message(error))
        }
    }

    // MARK: Web Push

    private func pushKey() -> HTTPAnswer {
        guard let signer, let key = try? signer.publicKey() else {
            return Self.error(503, "Notifications aren't available: the login keychain didn't give the key.")
        }
        return Self.json(["key": Base64URL.encode(key)])
    }

    struct SubscriptionBody: Decodable {
        struct Keys: Decodable {
            var p256dh: String
            var auth: String
        }
        var endpoint: String
        var keys: Keys
    }

    private func subscribe(_ body: Data, as passkey: RemoteDeviceID) async -> HTTPAnswer {
        guard let request = Self.decode(SubscriptionBody.self, body),
            let p256dh = Base64URL.decode(request.keys.p256dh), let auth = Base64URL.decode(request.keys.auth),
            let subscription = PushSubscription(endpoint: request.endpoint, p256dh: p256dh, auth: auth, addedAt: .now)
        else { return Self.error(400, "This browser's push service isn't one this Mac sends to.") }
        do {
            try await service.addPushSubscription(subscription, for: passkey)
            return Self.json(["push": true])
        } catch {
            return Self.error(503, Self.message(error))
        }
    }

    struct EndpointBody: Decodable {
        var endpoint: String
    }

    private func unsubscribe(_ body: Data, as passkey: RemoteDeviceID) async -> HTTPAnswer {
        guard let request = Self.decode(EndpointBody.self, body) else { return Self.error(400, "Not a subscription.") }
        do {
            try await service.removePushSubscription(request.endpoint, for: passkey)
            return Self.json(["push": false])
        } catch {
            return Self.error(503, Self.message(error))
        }
    }

    // MARK: Views

    static let viewPath = "/v1/web/view"

    // A signed-in browser's view: its passkey, the machine it names and the session that holds it.
    struct ViewTicket: Hashable, Sendable {
        let passkey: RemoteDeviceID
        let machine: String
        let cookie: String
    }

    // A view's WebSocket upgrade: the name, this origin, a live session and one machine. Nil leaves the request to
    // `answer`, whose status says why.
    func admitView(_ head: HTTPHead) async -> ViewTicket? {
        guard views != nil, head.method == "GET", head.path == Self.viewPath, screen(head) == nil,
            head.values("Origin") == [origin], let machine = Self.viewMachine(of: head.target),
            let cookie = Self.cookie(in: head), let passkey = await sessions.session(cookie)
        else { return nil }
        return ViewTicket(passkey: passkey, machine: machine, cookie: cookie)
    }

    // The upgrade `admitView` didn't take, or a GET that asked for none.
    private func viewRefusal(_ head: HTTPHead) -> HTTPAnswer {
        guard views != nil else { return Self.error(503, "This Mac serves no views.") }
        guard head.values("Origin") == [origin] else { return Self.error(403, "Not this page's origin.") }
        guard Self.viewMachine(of: head.target) != nil else { return Self.error(400, "That isn't a machine to view.") }
        var answer = Self.error(426, "A view opens as a WebSocket.")
        answer.fields.append(HTTPField("Upgrade", "websocket"))
        return answer
    }

    // One `machine` of 1 to 256 bytes, and nothing else in the query.
    static func viewMachine(of target: String) -> String? {
        guard let components = URLComponents(string: target), components.path == viewPath,
            let items = components.queryItems, items.count == 1, items[0].name == "machine",
            let machine = items[0].value, (1...DeviceProtocol.maximumMachineName).contains(machine.utf8.count)
        else { return nil }
        return machine
    }

    struct ViewOpening: Codable, Hashable {
        var opened: Bool?
        var error: String?
    }

    // osmatesd opens the view as the session's passkey. One text frame says `opened` or the error, as the API words
    // it, then the view's messages go both ways through the relay a paired Mac's take. The session's end, at Sign Out,
    // with its passkey, after its 12 hours or with the listener, ends the view as no longer allowed.
    func serveView(_ ticket: ViewTicket, on channel: any DeviceChannel) async {
        guard let views, let viewChannel else {
            return await refuseView("This Mac serves no views.", code: .remoteUnavailable, on: channel)
        }
        let (sessionEnded, ending) = AsyncStream.makeStream(of: Void.self)
        guard let hold = await sessions.hold(ticket.cookie, ended: { ending.finish() }) else {
            return await refuseView("Sign in with your passkey.", code: .deviceNotAllowed, on: channel)
        }
        let socket: FileHandle
        do {
            socket = try await views.openView(of: ticket.machine, as: ticket.passkey)
        } catch {
            await sessions.release(hold.view, of: ticket.cookie)
            let code = (error as? ServiceError)?.encodedCase ?? .remoteUnavailable
            return await refuseView(Self.message(error), code: code, on: channel)
        }
        activity()
        let worker = viewChannel(socket)
        await channel.send(Self.encoded(ViewOpening(opened: true)))
        let relay = ViewRelay(activity: activity)
        let reader = StreamReader(channel)
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await relay.host(channel, reader: reader, worker: worker)
                return false
            }
            group.addTask {
                for await _ in sessionEnded {}
                return !Task.isCancelled
            }
            group.addTask {
                try? await Task.sleep(for: hold.left)
                return !Task.isCancelled
            }
            if await group.next() == true {
                await channel.send(binary: ViewMessage.ended(.notAllowed).encoded)
                worker.close()
                await channel.close(nil)
            }
            ending.finish()
            group.cancelAll()
        }
        await sessions.release(hold.view, of: ticket.cookie)
    }

    private func refuseView(_ message: String, code: ServiceError.EncodedCase, on channel: any DeviceChannel) async {
        await channel.send(Self.encoded(ViewOpening(error: message)))
        await channel.close(DeviceRefusal(code: code.rawValue, message: message))
    }

    // MARK: - Sessions held for the helper

    public func keep(open: Set<RemoteSessionID>, detached: [RemoteDetachedSession], sequence: UInt64) async {}

    public func sweep() async {
        await sessions.sweep()
    }

    public func drain() async -> [RemoteDetachedSession] { [] }

    public func closeAll() async {}

    // MARK: - Answers

    static func cookie(in head: HTTPHead) -> String? {
        for field in head.values("Cookie") {
            for pair in field.split(separator: ";") {
                let parts = pair.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
                if parts.count == 2, parts[0] == TailnetListener.cookie { return String(parts[1]) }
            }
        }
        return nil
    }

    static func decode<Value: Decodable>(_ type: Value.Type, _ body: Data) -> Value? {
        guard body.count <= TailnetListener.maximumBody else { return nil }
        return try? JSONDecoder().decode(type, from: body)
    }

    static func encoded(_ value: some Encodable) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(value)) ?? Data("{}".utf8)
    }

    // The API's answers are never cached; `cookie` sets the session, and an empty one ends it.
    static func json(_ value: some Encodable, status: Int = 200, cookie: String? = nil) -> HTTPAnswer {
        var fields = WebPages.headers(type: "application/json")
        if let cookie {
            let lifetime = cookie.isEmpty ? 0 : Int(TailnetListener.sessionLifetime.components.seconds)
            fields.append(
                HTTPField(
                    "Set-Cookie",
                    "\(TailnetListener.cookie)=\(cookie); Secure; HttpOnly; SameSite=Strict; Path=/; Max-Age=\(lifetime)"
                ))
        }
        return HTTPAnswer(status: status, fields: fields, body: encoded(value))
    }

    static func error(_ status: Int, _ message: String) -> HTTPAnswer {
        json(["error": message], status: status)
    }

    struct Refusal: Encodable {
        var error: String
        // ServiceError's code, which the page reads for a snapshot that changed.
        var code: String?
    }

    static func refused(_ error: any Error) -> HTTPAnswer {
        json(Refusal(error: message(error), code: (error as? ServiceError)?.encodedCase.rawValue), status: 409)
    }

    static func message(_ error: any Error) -> String {
        guard let error = error as? ServiceError else { return "This Mac didn't answer." }
        switch error {
        case .deviceNotAllowed(let reason), .remoteUnavailable(let reason): return reason
        default: return error.description
        }
    }

    static func reason(_ error: any Error) -> String {
        switch error as? WebAuthn.Problem {
        case .wrongOrigin?, .crossOrigin?, .wrongSite?: "The passkey was made for another address."
        case .userNotVerified?, .userNotPresent?: "The passkey didn't verify you. Use Face ID, Touch ID or your code."
        case .notES256?: "This passkey's kind isn't one this Mac takes."
        case .countWentBack?: "This passkey's counter went back. Remove it and add it again."
        default: "The passkey's answer didn't check out. Try again."
        }
    }
}

// At most `perSecond` in any second; the rest are refused until the second has passed.
final class RateLimit: Sendable {
    private let perSecond: Int
    private let clock: @Sendable () -> ContinuousClock.Instant
    private let state = Mutex<(start: ContinuousClock.Instant?, count: Int)>((nil, 0))

    init(perSecond: Int, clock: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.perSecond = perSecond
        self.clock = clock
    }

    func admit() -> Bool {
        let now = clock()
        return state.withLock { state in
            if let start = state.start, now - start < .seconds(1) {
                guard state.count < perSecond else { return false }
                state.count += 1
                return true
            }
            state = (now, 1)
            return true
        }
    }
}
