import Crypto
import Foundation
import OSMatesApplication
import OSMatesDomain
import Security
import Synchronization
import os

// URLSession without cookies, caches or redirects: a push service answers 201, and anything else is its own word.
public final class URLSessionPushTransport: NSObject, PushTransport, URLSessionTaskDelegate, Sendable {
    private let session: URLSession

    public override init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        session = URLSession(configuration: configuration)
        super.init()
    }

    public func post(_ body: Data, to url: URL, headers: [HTTPField]) async throws -> Int {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        for field in headers {
            request.setValue(field.value, forHTTPHeaderField: field.name)
        }
        let (_, response) = try await session.data(for: request, delegate: self)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    public func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

// The person's new questions as Web Push messages to every browser that turned notifications on, from this Mac and
// no server of OSMates' (ADR-0174). A message names the Mac, the machine and the question, never guest text.
public actor WebPushSender {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "remote")

    private let macName: String
    private let requests: any RemoteDeviceRequests
    private let service: any RemotePasskeyHelperService
    private let signer: any PushSigner
    private let transport: any PushTransport
    private let wait: Duration
    private let now: @Sendable () -> Date
    private var site: TailnetName?
    private var passkeys: [TailnetPasskey] = []
    private var watching: Task<Void, Never>?
    private var reading: RemoteDeviceID?
    private var sent: Set<ApprovalID> = []

    public init(
        macName: String, requests: any RemoteDeviceRequests, service: any RemotePasskeyHelperService,
        signer: any PushSigner, transport: any PushTransport = URLSessionPushTransport(), wait: Duration = .seconds(30),
        now: @escaping @Sendable () -> Date = { .now }
    ) {
        self.macName = macName
        self.requests = requests
        self.service = service
        self.signer = signer
        self.transport = transport
        self.wait = wait
        self.now = now
    }

    // Questions are read only while some browser takes them, under that passkey's name in osmatesd.
    public func follow(_ passkeys: [TailnetPasskey], serving site: TailnetName?) {
        self.passkeys = passkeys
        self.site = site
        let reader = passkeys.first { !$0.subscriptions.isEmpty }?.id
        guard let reader, site != nil else {
            stop()
            return
        }
        guard watching == nil || reading != reader else { return }
        watching?.cancel()
        reading = reader
        watching = Task { await self.watch(as: reader) }
    }

    public func stop() {
        watching?.cancel()
        watching = nil
        reading = nil
    }

    // The questions waiting when it starts were shown already, on this Mac or another; only later ones are sent.
    private func watch(as reader: RemoteDeviceID) async {
        var sequence: UInt64?
        var first = true
        while !Task.isCancelled {
            guard let questions = try? await requests.questions(as: reader, after: sequence, waiting: wait) else {
                try? await Task.sleep(for: .seconds(5))
                continue
            }
            sequence = questions.map(\.sequence).max() ?? sequence
            let fresh = questions.filter { $0.state == .pending && !sent.contains($0.id) }
            sent.formUnion(fresh.map(\.id))
            if sent.count > 4096 {
                sent = Set(questions.filter { $0.state == .pending }.map(\.id))
            }
            if !first {
                for question in fresh {
                    await send(question)
                }
            }
            first = false
        }
    }

    func send(_ question: ApprovalRequest) async {
        guard let site else { return }
        let notice = WebPushNotice(mac: macName, machine: question.subject.machineName, question: question.id)
        for passkey in passkeys {
            for subscription in passkey.subscriptions {
                await send(notice.payload, to: subscription, of: passkey.id, site: site)
            }
        }
    }

    func send(_ payload: Data, to subscription: PushSubscription, of passkey: RemoteDeviceID, site: TailnetName)
        async
    {
        guard let url = subscription.url, PushSubscription.isService(url) else { return }
        do {
            let key = try signer.publicKey()
            let signer = signer
            guard
                let token = try WebPush.token(
                    endpoint: url, subject: TailnetListener.origin(site),
                    expires: now().addingTimeInterval(WebPush.tokenLifetime), sign: { try signer.sign($0) })
            else { return }
            let body = try WebPush.encrypt(payload, to: subscription)
            let status = try await transport.post(
                body, to: url,
                headers: [
                    HTTPField("Authorization", WebPush.authorization(token: token, key: key)),
                    HTTPField("Content-Encoding", "aes128gcm"), HTTPField("Content-Type", "application/octet-stream"),
                    HTTPField("TTL", String(WebPush.timeToLive)), HTTPField("Urgency", "high"),
                ])
            if WebPush.isGone(status: status) {
                try? await service.removePushSubscription(subscription.endpoint, for: passkey)
            } else if !(200..<300).contains(status) {
                Self.logger.error("A push service answered \(status, privacy: .public)")
            }
        } catch {
            Self.logger.error("A Web Push message wasn't sent: \(String(describing: error), privacy: .public)")
        }
    }
}

// The VAPID key in the person's login keychain, kept as the device key is, with the helper on its access list: made the
// first time a browser subscribes, found again by its label and tag (ADR-0151 point 3, ADR-0174).
public final class KeychainPushSigner: PushSigner, Sendable {
    public static let label = "OSMates web push"
    static let tag = Data("com.osmates.OSMates.webpush".utf8)

    private let keychain: DeviceKeychain
    private let key = Mutex<KeyBox?>(nil)

    public init(keychain: DeviceKeychain) {
        self.keychain = keychain
    }

    public func publicKey() throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(try privateKey()),
            let point = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?, point.count == 65
        else { throw DeviceKeyFailure(.unreadable) }
        return point
    }

    public func sign(_ data: Data) throws -> Data {
        var error: Unmanaged<CFError>?
        guard
            let der = SecKeyCreateSignature(
                try privateKey(), .ecdsaSignatureMessageX962SHA256, data as CFData, &error) as Data?
        else {
            let code = error.map { CFErrorGetCode($0.takeRetainedValue()) } ?? Int(errSecParam)
            throw DeviceKeyFailure(
                KeychainIdentities.problem(of: OSStatus(truncatingIfNeeded: code), withDialog: false))
        }
        return try Self.raw(der)
    }

    // JWS wants r and s, 32 bytes each; Security gives X9.62's DER.
    static func raw(_ der: Data) throws -> Data {
        guard let signature = try? P256.Signing.ECDSASignature(derRepresentation: der) else {
            throw DeviceKeyFailure(.unreadable)
        }
        return signature.rawRepresentation
    }

    private func privateKey() throws -> SecKey {
        if let found = key.withLock({ $0 }) { return found.key }
        let made = try keychain.quietly { KeyBox(key: try Self.findOrMake()) }
        key.withLock { $0 = made }
        return made.key
    }

    // SecKey is thread-safe, as Security's documentation says, but not marked Sendable.
    private struct KeyBox: @unchecked Sendable {
        let key: SecKey
    }

    // The file-based keychain may ignore a query's attributes, so each key's label and tag are checked here.
    private static func findOrMake() throws -> SecKey {
        let query: [CFString: Any] = [
            kSecClass: kSecClassKey, kSecAttrKeyClass: kSecAttrKeyClassPrivate, kSecReturnRef: true,
            kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll,
        ]
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecSuccess, let items = found as? [[CFString: Any]] {
            for item in items
            where item[kSecAttrLabel] as? String == label && item[kSecAttrApplicationTag] as? Data == tag {
                guard let reference = item[kSecValueRef], CFGetTypeID(reference as CFTypeRef) == SecKeyGetTypeID()
                else { continue }
                return unsafeDowncast(reference as CFTypeRef, to: SecKey.self)
            }
        } else if status != errSecItemNotFound {
            throw DeviceKeyFailure(KeychainIdentities.problem(of: status, withDialog: false))
        }
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
            kSecPrivateKeyAttrs: [kSecAttrIsPermanent: true, kSecAttrLabel: label, kSecAttrApplicationTag: tag],
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw DeviceKeyFailure(.unreadable)
        }
        return key
    }
}
