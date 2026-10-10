import Foundation

// An agent's build: the SHA-256 of its executable, which tells two builds apart where the version does not
// (ADR-0040).
public struct GuestAgentBuild: Hashable, Sendable, CustomStringConvertible {
    public let hex: String

    public init(_ hex: String) throws {
        guard Self.isSHA256(hex) else { throw GuestAgentIdentityError.invalidBuild(hex) }
        self.hex = hex
    }

    // As people read it.
    public var short: String { String(hex.prefix(8)) }

    public var description: String { hex }

    static func isSHA256(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }
}

extension GuestAgentBuild: Codable {
    public init(from decoder: any Decoder) throws {
        try self.init(try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hex)
    }
}

// What an agent says about itself in every hello.
public struct GuestAgentIdentity: Codable, Hashable, Sendable, CustomStringConvertible {
    public var version: String
    public var build: GuestAgentBuild
    public var system: GuestOperatingSystem
    public var architecture: String
    // The last update that did not replace this agent.
    public var failedUpdate: GuestAgentFailedUpdate?

    public init(
        version: String, build: GuestAgentBuild, system: GuestOperatingSystem, architecture: String,
        failedUpdate: GuestAgentFailedUpdate? = nil
    ) {
        self.version = version
        self.build = build
        self.system = system
        self.architecture = architecture
        self.failedUpdate = failedUpdate
    }

    // The guest is untrusted: its text is short and printable.
    public func validate() throws {
        guard (1...64).contains(version.utf8.count),
            version.unicodeScalars.allSatisfy({ (0x20...0x7E).contains($0.value) })
        else { throw GuestAgentIdentityError.invalidVersion }
        guard (1...32).contains(architecture.utf8.count),
            architecture.utf8.allSatisfy({ (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x5F })
        else { throw GuestAgentIdentityError.invalidArchitecture }
    }

    public var description: String { "\(version) (\(build.short))" }
}

public struct GuestAgentFailedUpdate: Codable, Hashable, Sendable {
    // The build the update would have installed.
    public var build: GuestAgentBuild
    // Text from the guest: control characters become spaces, and it ends within 1 KiB.
    public var reason: String

    public init(build: GuestAgentBuild, reason: String) {
        self.build = build
        self.reason = Self.printable(reason)
    }

    public static let maximumReason = 1024

    public static func printable(_ text: String) -> String {
        var result = ""
        for character in text {
            let shown: Character =
                character.unicodeScalars.contains { $0.properties.generalCategory == .control } ? " " : character
            guard result.utf8.count + shown.utf8.count <= maximumReason else { break }
            result.append(shown)
        }
        return result
    }
}

public enum GuestAgentIdentityError: Error, Equatable, Sendable {
    case invalidBuild(String)
    case invalidVersion
    case invalidArchitecture
}

extension GuestAgentIdentityError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .invalidBuild(let build):
            "\"\(build.prefix(80))\" is not an agent's build, a SHA-256 in lowercase hexadecimal."
        case .invalidVersion:
            "The agent's version is not 1 to 64 printable characters."
        case .invalidArchitecture:
            "The agent's architecture is not 1 to 32 lowercase letters, digits and underscores."
        }
    }
}
