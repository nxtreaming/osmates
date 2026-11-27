import Foundation

// Any app may open these, so Sign In only opens the account's page, which the person finishes or closes (ADR-0164).
public enum AccountLink: Hashable, Sendable, CaseIterable {
    case settings
    case signIn

    static let host = "account"
    static let signInPath = "/sign-in"

    public var url: URL {
        var components = URLComponents()
        components.scheme = AppLink.scheme
        components.host = Self.host
        if self == .signIn {
            components.path = Self.signInPath
        }
        guard let url = components.url else { preconditionFailure("The account's links are made of known parts.") }
        return url
    }

    // Exactly the links `url` makes: an escaped character never stands in for one of theirs.
    public init?(_ url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            components.scheme?.lowercased() == AppLink.scheme, components.percentEncodedHost == Self.host,
            components.user == nil, components.password == nil, components.port == nil, components.query == nil,
            components.fragment == nil
        else { return nil }
        switch components.percentEncodedPath {
        case "": self = .settings
        case Self.signInPath: self = .signIn
        default: return nil
        }
    }
}
