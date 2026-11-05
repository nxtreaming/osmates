import Foundation
import OSMatesDomain

// osmates.com's private beta, as a tester's Mac calls it with its token in OSMates-Beta-Token (ADR-0154).
public protocol BetaService: Sendable {
    // POST /beta/api/token: a link's code and its verifier for the Mac's token.
    func token(code: String, verifier: String) async throws -> BetaToken
    // DELETE /beta/api/token.
    func forget(token: String) async throws
    // GET /beta/api/me.
    func membership(token: String) async throws -> BetaMembership
}

public enum BetaServiceError: Error, Hashable, Sendable, CustomStringConvertible {
    case invalidRequest
    // The code was traded already, is more than 5 minutes old, or the verifier is not its challenge's.
    case invalidGrant
    case slowDown
    // No token, or one osmates.com doesn't know.
    case notConnected
    // Not a tester now.
    case notATester
    // Discord doesn't answer.
    case unavailable
    case unreachable(String)

    public var description: String {
        switch self {
        case .invalidRequest: "osmates.com refused the request as malformed"
        case .invalidGrant: "osmates.com no longer takes the link's code"
        case .slowDown: "osmates.com asks to wait before trying again"
        case .notConnected: "osmates.com doesn't know this Mac"
        case .notATester: "osmates.com says this account isn't a beta tester now"
        case .unavailable: "osmates.com can't reach Discord"
        case .unreachable(let reason): "osmates.com could not be reached: \(reason)"
        }
    }
}

// A page in the person's browser that ends at a link of the app's scheme, which only this session receives.
public protocol WebAuthentication: Sendable {
    func authenticate(at url: URL, callbackScheme: String) async throws -> URL
}

public enum WebAuthenticationError: Error, Hashable, Sendable, CustomStringConvertible {
    // The person closed the page.
    case cancelled
    case failed(String)

    public var description: String {
        switch self {
        case .cancelled: "the sign-in was cancelled"
        case .failed(let reason): "the browser could not sign in: \(reason)"
        }
    }
}
