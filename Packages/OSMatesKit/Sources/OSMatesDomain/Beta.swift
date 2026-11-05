import CryptoKit
import Foundation

// No description here shows a token, a code or a verifier (ADR-0154).

// GET /beta/api/me's `access`.
public enum BetaAccess: String, Codable, Hashable, Sendable, CaseIterable {
    case active
    // In the server with the Beta role, the rules not accepted yet.
    case rules
    case ended
    // Discord doesn't answer and the last good check is more than 72 hours old.
    case unavailable
}

public struct BetaMembership: Hashable, Sendable {
    public var name: String
    public var access: BetaAccess

    public init(name: String, access: BetaAccess) {
        self.name = name
        self.access = access
    }

    // No control, format or separator character that could make Settings' line say something else.
    public static func isName(_ name: String) -> Bool {
        (1...100).contains(name.count) && name.trimmingCharacters(in: .whitespaces) == name
            && !name.unicodeScalars.contains { scalar in
                switch scalar.properties.generalCategory {
                case .control, .format, .lineSeparator, .paragraphSeparator: true
                default: false
                }
            }
    }
}

// The Mac's token and the tester it belongs to, as POST /beta/api/token answers.
public struct BetaToken: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    // Sparkle's requests and the app's carry it here, never in Authorization, which URLSession reserves.
    public static let header = "OSMates-Beta-Token"

    public let token: String
    public let name: String

    // A token goes into a header: base64url and the other unreserved characters only.
    public init?(token: String, name: String) {
        guard BetaLink.isUnreserved(token, length: 16...512), BetaMembership.isName(name) else { return nil }
        self.token = token
        self.name = name
    }

    public var description: String { "a beta token of \(name)" }
    public var debugDescription: String { description }
}

// One link: RFC 7636 with S256 and a state, each 32 random bytes in base64url, 43 characters.
public struct BetaLink: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let callbackScheme = "osmates"
    static let callbackHost = "beta"
    static let callbackPath = "/linked"

    public let state: String
    public let verifier: String

    public init(state: String, verifier: String) {
        self.state = state
        self.verifier = verifier
    }

    public static func random() -> BetaLink {
        BetaLink(state: randomValue(), verifier: randomValue())
    }

    static func randomValue() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { base64url(Data($0)) }
    }

    public var challenge: String {
        Self.base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    // GET /beta/app/authorize, which redirects to osmates://beta/linked with this state.
    public func authorization(at site: URL) -> URL {
        var components = URLComponents()
        components.scheme = site.scheme
        components.host = site.host()
        components.port = site.port
        components.path = "/beta/app/authorize"
        components.queryItems = [
            URLQueryItem(name: "state", value: state), URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]
        guard let url = components.url else { preconditionFailure("The site's URL has a scheme and a host.") }
        return url
    }

    public var description: String { "a beta link" }
    public var debugDescription: String { description }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacing("+", with: "-").replacing("/", with: "_").replacing("=", with: "")
    }

    // RFC 3986's unreserved characters, as the site takes a state and a verifier.
    static func isUnreserved(_ value: String, length: ClosedRange<Int>) -> Bool {
        length.contains(value.utf8.count)
            && value.utf8.allSatisfy { byte in
                switch byte {
                case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                    UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"),
                    UInt8(ascii: "~"):
                    true
                default: false
                }
            }
    }
}

// osmates://beta/linked, the page's last redirect: a code or a refusal, with the state the app sent.
public struct BetaCallback: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Refusal: String, Hashable, Sendable, CaseIterable {
        // Not a tester, the rules not accepted, or the sign-in cancelled at Discord.
        case accessDenied = "access_denied"
        // Discord doesn't answer.
        case temporarilyUnavailable = "temporarily_unavailable"
    }

    public enum Answer: Hashable, Sendable {
        case code(String)
        case refused(Refusal)
    }

    public let state: String
    public let answer: Answer

    // Every link to osmates://beta/linked, which only the web session takes: the app's own handler drops them unread.
    public static func isCallback(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return components.scheme?.lowercased() == BetaLink.callbackScheme
            && components.host?.lowercased() == BetaLink.callbackHost && components.path == BetaLink.callbackPath
    }

    // A state and either one code or one known error, nothing else.
    public init?(_ url: URL) {
        guard Self.isCallback(url), let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            components.user == nil, components.password == nil, components.port == nil, components.fragment == nil
        else { return nil }
        let items = components.queryItems ?? []
        guard Set(items.map(\.name)).count == items.count, items.count == 2,
            let state = items.first(where: { $0.name == "state" })?.value,
            BetaLink.isUnreserved(state, length: 16...128)
        else { return nil }
        if let code = items.first(where: { $0.name == "code" })?.value {
            guard BetaLink.isUnreserved(code, length: 16...512) else { return nil }
            answer = .code(code)
        } else if let error = items.first(where: { $0.name == "error" })?.value.flatMap(Refusal.init(rawValue:)) {
            answer = .refused(error)
        } else {
            return nil
        }
        self.state = state
    }

    public var description: String {
        switch answer {
        case .code: "a beta link's code"
        case .refused(let refusal): "a beta link's \(refusal.rawValue)"
        }
    }

    public var debugDescription: String { description }
}
