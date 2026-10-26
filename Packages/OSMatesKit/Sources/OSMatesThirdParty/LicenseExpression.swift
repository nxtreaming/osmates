import Foundation

// An SPDX license expression (SPDX 2.3 annex D), where WITH binds tighter than AND, and AND tighter than OR.
public indirect enum LicenseExpression: Hashable, Sendable, CustomStringConvertible {
    case license(String)
    case exception(String, String)
    case all([LicenseExpression])
    case any([LicenseExpression])

    public init(parsing text: String) throws {
        var parser = Parser(text: text)
        self = try parser.expression()
        guard parser.isAtEnd else { throw parser.failure("unexpected '\(parser.peek ?? "")'") }
    }

    // Cargo's `license` field, where the legacy "A/B" means "A OR B".
    public init(cargo text: String) throws {
        try self.init(parsing: text.replacing("/", with: " OR "))
    }

    public var licenseReferences: Set<String> {
        switch self {
        case .license(let identifier): identifier.hasPrefix("LicenseRef-") ? [identifier] : []
        case .exception(let identifier, _): identifier.hasPrefix("LicenseRef-") ? [identifier] : []
        case .all(let terms), .any(let terms): terms.reduce(into: []) { $0.formUnion($1.licenseReferences) }
        }
    }

    public var description: String {
        switch self {
        case .license(let identifier): identifier
        case .exception(let identifier, let exception): "\(identifier) WITH \(exception)"
        case .all(let terms):
            terms.map { if case .any = $0 { "(\($0))" } else { $0.description } }.joined(separator: " AND ")
        case .any(let terms): terms.map(\.description).joined(separator: " OR ")
        }
    }

    private struct Parser {
        let text: String
        var tokens: [String]
        var position = 0

        init(text: String) {
            self.text = text
            tokens = text.replacing("(", with: " ( ").replacing(")", with: " ) ")
                .split(whereSeparator: \.isWhitespace).map(String.init)
        }

        var isAtEnd: Bool { position == tokens.count }
        var peek: String? { isAtEnd ? nil : tokens[position] }

        func failure(_ reason: String) -> ThirdPartyError {
            .malformedLicense(text, reason)
        }

        mutating func next() throws -> String {
            guard let token = peek else { throw failure("it ends too early") }
            position += 1
            return token
        }

        mutating func expression() throws -> LicenseExpression {
            var terms = [try conjunction()]
            while peek == "OR" {
                position += 1
                terms.append(try conjunction())
            }
            return terms.count == 1 ? terms[0] : .any(terms)
        }

        mutating func conjunction() throws -> LicenseExpression {
            var terms = [try term()]
            while peek == "AND" {
                position += 1
                terms.append(try term())
            }
            return terms.count == 1 ? terms[0] : .all(terms)
        }

        mutating func term() throws -> LicenseExpression {
            let token = try next()
            if token == "(" {
                let inner = try expression()
                guard try next() == ")" else { throw failure("a parenthesis is not closed") }
                return inner
            }
            guard Self.isIdentifier(token) else { throw failure("'\(token)' is not a license identifier") }
            guard peek == "WITH" else { return .license(token) }
            position += 1
            let exception = try next()
            guard Self.isIdentifier(exception) else { throw failure("WITH needs an exception, not '\(exception)'") }
            return .exception(token, exception)
        }

        static func isIdentifier(_ token: String) -> Bool {
            let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-")
            let name = token.hasSuffix("+") ? String(token.dropLast()) : token
            return !name.isEmpty && !["AND", "OR", "WITH"].contains(name) && name.allSatisfy(allowed.contains)
        }
    }
}
