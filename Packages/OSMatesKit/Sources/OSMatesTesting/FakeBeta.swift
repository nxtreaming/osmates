import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// osmates.com's beta API as a script: the token's answer, /me's and the forget's; every call is kept.
public final class FakeBetaService: BetaService {
    public struct Trade: Hashable, Sendable {
        public var code: String
        public var verifier: String
    }

    private struct State {
        var token: Result<BetaToken, BetaServiceError>
        var membership: Result<BetaMembership, BetaServiceError>
        var forget: BetaServiceError?
        var trades: [Trade] = []
        var forgotten: [String] = []
        var asked: [String] = []
        var holdsMemberships = false
        var heldMemberships: [CheckedContinuation<Void, Never>] = []
        var watchers: [CheckedContinuation<Void, Never>] = []
    }

    private let state: Mutex<State>

    public init(
        token: Result<BetaToken, BetaServiceError>, membership: Result<BetaMembership, BetaServiceError>,
        forget: BetaServiceError? = nil
    ) {
        state = Mutex(State(token: token, membership: membership, forget: forget))
    }

    public var trades: [Trade] { state.withLock { $0.trades } }
    // The tokens each forget and /me carried.
    public var forgotten: [String] { state.withLock { $0.forgotten } }
    public var asked: [String] { state.withLock { $0.asked } }

    public var token: Result<BetaToken, BetaServiceError> {
        get { state.withLock { $0.token } }
        set { state.withLock { $0.token = newValue } }
    }

    public var membership: Result<BetaMembership, BetaServiceError> {
        get { state.withLock { $0.membership } }
        set { state.withLock { $0.membership = newValue } }
    }

    // Each /me then waits until `releaseMemberships()`, and answers what `membership` says at the release.
    public func holdMemberships() {
        state.withLock { $0.holdsMemberships = true }
    }

    public func releaseMemberships() {
        let held = state.withLock { state in
            state.holdsMemberships = false
            defer { state.heldMemberships = [] }
            return state.heldMemberships
        }
        for continuation in held {
            continuation.resume()
        }
    }

    // Returns once a /me waits.
    public func untilAMembershipWaits() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let waits = state.withLock { state in
                if state.heldMemberships.isEmpty {
                    state.watchers.append(continuation)
                }
                return !state.heldMemberships.isEmpty
            }
            if waits {
                continuation.resume()
            }
        }
    }

    public func token(code: String, verifier: String) async throws -> BetaToken {
        try state.withLock { state in
            state.trades.append(Trade(code: code, verifier: verifier))
            return try state.token.get()
        }
    }

    public func forget(token: String) async throws {
        try state.withLock { state in
            state.forgotten.append(token)
            if let error = state.forget { throw error }
        }
    }

    public func membership(token: String) async throws -> BetaMembership {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let watchers = state.withLock { state -> [CheckedContinuation<Void, Never>]? in
                state.asked.append(token)
                guard state.holdsMemberships else { return nil }
                state.heldMemberships.append(continuation)
                defer { state.watchers = [] }
                return state.watchers
            }
            guard let watchers else {
                continuation.resume()
                return
            }
            for watcher in watchers {
                watcher.resume()
            }
        }
        return try state.withLock { try $0.membership.get() }
    }
}

// The person's browser: each page it opens ends as `answer` says, from the URL it opened.
public final class FakeWebAuthentication: WebAuthentication {
    public enum Answer: Sendable {
        // osmates://beta/linked with the code and the page's own state.
        case code(String)
        // osmates://beta/linked with this error and the page's own state.
        case refusal(String)
        case otherState(code: String)
        case link(URL)
        case failure(WebAuthenticationError)
        // The page stays open until the sign-in's task is cancelled, as a session closes then.
        case open
    }

    private let state: Mutex<(answer: Answer, opened: [URL], callbacks: [BrowserCallback])>

    public init(_ answer: Answer) {
        state = Mutex((answer, [], []))
    }

    public var answer: Answer {
        get { state.withLock { $0.answer } }
        set { state.withLock { $0.answer = newValue } }
    }

    public var opened: [URL] { state.withLock { $0.opened } }
    public var callbacks: [BrowserCallback] { state.withLock { $0.callbacks } }

    public func authenticate(at url: URL, callback: BrowserCallback) async throws -> URL {
        let answer = state.withLock { state in
            state.opened.append(url)
            state.callbacks.append(callback)
            return state.answer
        }
        let pageState =
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value
            ?? ""
        let link: (String, String) -> URL = { name, value in
            var components = URLComponents()
            components.scheme = "osmates"
            components.host = "beta"
            components.path = "/linked"
            components.queryItems = [
                URLQueryItem(name: name, value: value), URLQueryItem(name: "state", value: pageState),
            ]
            return components.url ?? url
        }
        switch answer {
        case .code(let code):
            return link("code", code)
        case .refusal(let error):
            return link("error", error)
        case .otherState(let code):
            var components = URLComponents(url: link("code", code), resolvingAgainstBaseURL: false)
            components?.queryItems?[1].value = BetaLink.random().state
            return components?.url ?? url
        case .link(let url):
            return url
        case .failure(let error):
            throw error
        case .open:
            try? await Task.sleep(for: .seconds(3_600))
            throw WebAuthenticationError.cancelled
        }
    }
}
