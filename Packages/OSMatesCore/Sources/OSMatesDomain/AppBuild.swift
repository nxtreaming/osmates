import Foundation

// The app's version, the kSecCodeInfoUnique of OSMates.app and its engine revision (ADR-0093).
public struct AppBuild: Codable, Hashable, Sendable, CustomStringConvertible {
    public static let unsignedSignature = "unsigned"
    // What a process replaced before it read its build sends; it is no build, so it never matches one.
    public static let replacedSignature = "replaced"

    public var version: String
    // Hexadecimal; every build without a signature is the one build `unsigned`.
    public var signature: String
    // The SHA-256 of the engine's sources the build phase writes into the app's Info.plist; nil without it.
    public var engine: String?

    public init(version: String, signature: String, engine: String? = nil) {
        self.version = version
        self.signature = signature
        self.engine = engine
    }

    public static func unsigned(version: String, engine: String? = nil) -> AppBuild {
        AppBuild(version: version, signature: unsignedSignature, engine: engine)
    }

    public var isUnsigned: Bool { signature == Self.unsignedSignature }

    // Every field alike: `==` compares the signature alone, which every unsigned build shares.
    public func isIdentical(to other: AppBuild) -> Bool {
        version == other.version && signature == other.signature && engine == other.engine
    }

    public static func == (lhs: AppBuild, rhs: AppBuild) -> Bool {
        lhs.signature == rhs.signature
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(signature)
    }

    // "0.2.0 (1a2b3c4d)"
    public var description: String {
        "\(version) (\(signature.prefix(8)))"
    }
}
