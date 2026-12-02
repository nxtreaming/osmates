import Foundation
import OSMatesDomain

// A page in the person's browser that ends at the callback's address, which only this session receives.
public protocol WebAuthentication: Sendable {
    func authenticate(at url: URL, callback: BrowserCallback) async throws -> URL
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
