import Foundation
import OSMatesDomain
import Synchronization

// A tester's Mac and osmates.com's private beta (ADR-0154).
public final class BetaAccount: Sendable {
    public static let tokenKey = "token"

    private let site: URL
    private let service: any BetaService
    private let web: any WebAuthentication
    private let secrets: any SecretStore
    // A delete after a request must not take a token that a link stored meanwhile.
    private let keychain = Mutex(())

    public init(site: URL, service: any BetaService, web: any WebAuthentication, secrets: any SecretStore) {
        self.site = site
        self.service = service
        self.web = web
        self.secrets = secrets
    }

    // Nil when the Mac isn't connected; a throw when the keychain can't be read.
    public func storedToken() throws -> String? {
        try keychain.withLock { _ in try secrets.secret(for: Self.tokenKey) }
    }

    // Nil also when the keychain can't be read, as the updater's start takes it.
    public var token: String? {
        try? storedToken()
    }

    // The tester's Discord name; a BetaLinkFailure otherwise.
    public func link() async throws -> String {
        let link = BetaLink.random()
        let answer: URL
        do {
            answer = try await web.authenticate(
                at: link.authorization(at: site), callback: .customScheme(BetaLink.callbackScheme))
        } catch WebAuthenticationError.cancelled {
            throw BetaLinkFailure.cancelled
        } catch WebAuthenticationError.failed(let reason) {
            throw BetaLinkFailure.browser(reason)
        } catch {
            throw BetaLinkFailure.browser(String(describing: error))
        }
        guard let callback = BetaCallback(answer) else { throw BetaLinkFailure.unexpectedAnswer }
        guard callback.state == link.state else { throw BetaLinkFailure.stateMismatch }
        let code: String
        switch callback.answer {
        case .refused(.accessDenied): throw BetaLinkFailure.accessDenied
        case .refused(.temporarilyUnavailable): throw BetaLinkFailure.temporarilyUnavailable
        case .code(let value): code = value
        }
        let token: BetaToken
        do {
            token = try await service.token(code: code, verifier: link.verifier)
        } catch let error as BetaServiceError {
            throw BetaLinkFailure(error)
        } catch {
            throw BetaLinkFailure.unreachable(String(describing: error))
        }
        do {
            try keychain.withLock { _ in try secrets.store(token.token, for: Self.tokenKey) }
        } catch {
            throw BetaLinkFailure.keychain(String(describing: error))
        }
        return token.name
    }

    // Forgotten here whatever the site answers, and deleted even when the keychain can't read it.
    public func unlink() async throws {
        let token: String?
        do {
            token = try storedToken()
        } catch {
            try keychain.withLock { _ in try secrets.removeSecret(for: Self.tokenKey) }
            return
        }
        guard let token else { return }
        try? await service.forget(token: token)
        try forget(token)
    }

    // The site's 401 means the token is gone there, so it goes here too.
    public func connection() async -> BetaConnection {
        let token: String?
        do {
            token = try storedToken()
        } catch {
            return .unchecked
        }
        guard let token else { return .notConnected }
        do {
            return .connected(try await service.membership(token: token))
        } catch BetaServiceError.notConnected {
            try? forget(token)
            return .notConnected
        } catch BetaServiceError.notATester {
            return .ended
        } catch {
            return .unchecked
        }
    }

    private func forget(_ token: String) throws {
        try keychain.withLock { _ in
            guard try secrets.secret(for: Self.tokenKey) == token else { return }
            try secrets.removeSecret(for: Self.tokenKey)
        }
    }
}

public enum BetaConnection: Hashable, Sendable {
    case notConnected
    case connected(BetaMembership)
    // A token the site refuses for someone who isn't a tester now.
    case ended
    // No answer: the keychain, the network, Discord or an answer outside the contract.
    case unchecked
}

public enum BetaLinkFailure: Error, Hashable, Sendable, CustomStringConvertible {
    case cancelled
    case browser(String)
    case unexpectedAnswer
    // A callback for another link: its code is never traded.
    case stateMismatch
    case accessDenied
    case temporarilyUnavailable
    case expired
    case slowDown
    case refused
    case unreachable(String)
    case keychain(String)

    init(_ error: BetaServiceError) {
        self =
            switch error {
            case .invalidGrant: .expired
            case .slowDown: .slowDown
            case .invalidRequest, .notConnected: .refused
            case .notATester: .accessDenied
            case .unavailable: .temporarilyUnavailable
            case .unreachable(let reason): .unreachable(reason)
            }
    }

    public var description: String {
        switch self {
        case .cancelled: "the sign-in was cancelled"
        case .browser(let reason): reason
        case .unexpectedAnswer: "osmates.com's answer is not a link of the beta"
        case .stateMismatch: "the answer belongs to another sign-in"
        case .accessDenied: "osmates.com says this Discord account isn't a beta tester"
        case .temporarilyUnavailable: "osmates.com can't reach Discord"
        case .expired: "the sign-in took too long"
        case .slowDown: "osmates.com asks to wait a minute"
        case .refused: "osmates.com refused the link"
        case .unreachable(let reason): "osmates.com could not be reached: \(reason)"
        case .keychain(let reason): "the keychain refused the token: \(reason)"
        }
    }
}
