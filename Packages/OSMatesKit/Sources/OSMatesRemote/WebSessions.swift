import Crypto
import Foundation
import OSMatesDomain

// What a browser at the tailnet name holds between requests: WebAuthn challenges, each good once for 2 minutes, and
// the sessions of the `__Host-osm` cookie, 12 hours at most and 30 minutes without a request. They live in the helper's
// memory only, and a session ends with its passkey (ADR-0174).
public actor WebSessions {
    public struct Limits: Sendable {
        public var challenges: Int
        public var sessions: Int

        public init(challenges: Int = 64, sessions: Int = 256) {
            self.challenges = challenges
            self.sessions = sessions
        }
    }

    struct Challenge {
        var bytes: Data
        var expires: Date
        // A registration's: the link's code it answers and the user handle the passkey keeps.
        var code: String?
        var user: Data?
    }

    struct Session {
        var passkey: RemoteDeviceID
        var started: Date
        var used: Date
    }

    private let limits: Limits
    private let now: @Sendable () -> Date
    private var challenges: [String: Challenge] = [:]
    private var sessions: [String: Session] = [:]
    private var passkeys: [RemoteDeviceID: TailnetPasskey] = [:]

    public init(limits: Limits = Limits(), now: @escaping @Sendable () -> Date = { .now }) {
        self.limits = limits
        self.now = now
    }

    static func seconds(_ duration: Duration) -> TimeInterval {
        TimeInterval(duration.components.seconds)
    }

    static func random(_ count: Int) -> Data {
        SymmetricKey(size: SymmetricKeySize(bitCount: count * 8)).withUnsafeBytes { Data($0) }
    }

    // osmatesd's passkeys while the listener is on: a session whose passkey went ends here.
    public func follow(_ passkeys: [TailnetPasskey]) {
        self.passkeys = Dictionary(passkeys.map { ($0.id, $0) }) { first, _ in first }
        sessions = sessions.filter { self.passkeys[$0.value.passkey] != nil }
    }

    func admit(_ passkey: TailnetPasskey) {
        passkeys[passkey.id] = passkey
    }

    func passkey(_ id: RemoteDeviceID) -> TailnetPasskey? {
        passkeys[id]
    }

    func passkey(credential: Data) -> TailnetPasskey? {
        passkeys.values.first { $0.credential == credential }
    }

    // A ticket the page sends back with its answer, so a challenge is found without reading the client's data first.
    func challenge(for code: String? = nil) -> (ticket: String, challenge: Data, user: Data?) {
        sweep()
        if challenges.count >= limits.challenges,
            let oldest = challenges.min(by: { $0.value.expires < $1.value.expires })
        {
            challenges[oldest.key] = nil
        }
        let ticket = Base64URL.encode(Self.random(16))
        let bytes = Self.random(WebAuthn.challengeSize)
        let user = code == nil ? nil : Self.random(16)
        challenges[ticket] = Challenge(
            bytes: bytes, expires: now().addingTimeInterval(Self.seconds(TailnetListener.challengeLifetime)),
            code: code,
            user: user)
        return (ticket, bytes, user)
    }

    // Once: a second answer to the same challenge finds nothing.
    func take(_ ticket: String, code: String? = nil) -> Data? {
        guard let found = challenges.removeValue(forKey: ticket), found.expires > now(), found.code == code else {
            return nil
        }
        return found.bytes
    }

    // The cookie's value, 256 random bits; only its digest is kept.
    func open(_ passkey: RemoteDeviceID) -> String {
        sweep()
        if sessions.count >= limits.sessions, let oldest = sessions.min(by: { $0.value.used < $1.value.used }) {
            sessions[oldest.key] = nil
        }
        let value = Base64URL.encode(Self.random(32))
        let at = now()
        sessions[Self.digest(value)] = Session(passkey: passkey, started: at, used: at)
        return value
    }

    // The passkey of a live session, which the request keeps alive.
    func session(_ cookie: String?) -> RemoteDeviceID? {
        guard let cookie, cookie.utf8.count == 43 else { return nil }
        let key = Self.digest(cookie)
        guard var found = sessions[key] else { return nil }
        let at = now()
        guard passkeys[found.passkey] != nil,
            at.timeIntervalSince(found.started) < Self.seconds(TailnetListener.sessionLifetime),
            at.timeIntervalSince(found.used) < Self.seconds(TailnetListener.sessionIdle)
        else {
            sessions[key] = nil
            return nil
        }
        found.used = at
        sessions[key] = found
        return found.passkey
    }

    func end(_ cookie: String?) {
        guard let cookie else { return }
        sessions[Self.digest(cookie)] = nil
    }

    public func endAll() {
        sessions = [:]
        challenges = [:]
    }

    public func sweep() {
        let at = now()
        challenges = challenges.filter { $0.value.expires > at }
        sessions = sessions.filter {
            at.timeIntervalSince($0.value.started) < Self.seconds(TailnetListener.sessionLifetime)
                && at.timeIntervalSince($0.value.used) < Self.seconds(TailnetListener.sessionIdle)
        }
    }

    var sessionCount: Int { sessions.count }

    static func digest(_ value: String) -> String {
        Base64URL.encode(Data(SHA256.hash(data: Data(value.utf8))))
    }
}
