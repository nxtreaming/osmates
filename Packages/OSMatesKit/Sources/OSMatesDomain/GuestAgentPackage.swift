import Foundation

// What puts the app's build of the agent in a guest, as a first install does: the agent itself in Linux and Windows,
// OSMates Agent.pkg in macOS (ADR-0040).
public struct GuestAgentPackage: Hashable, Sendable, CustomStringConvertible {
    public var system: GuestOperatingSystem
    public var architecture: String
    public var version: String
    // The build of the agent the payload installs.
    public var agentBuild: GuestAgentBuild
    public var payload: Data
    public var payloadSHA256: String

    public init(
        system: GuestOperatingSystem, architecture: String, version: String, agentBuild: GuestAgentBuild,
        payload: Data, payloadSHA256: String
    ) {
        self.system = system
        self.architecture = architecture
        self.version = version
        self.agentBuild = agentBuild
        self.payload = payload
        self.payloadSHA256 = payloadSHA256
    }

    public var description: String { "\(version) (\(agentBuild.short))" }

    // Agents of every build refuse a larger update.
    public static let maximumPayload = 64 << 20

    // Where the agent is installed: root's in Linux and macOS; Windows finds the service's by its name.
    public static func program(for system: GuestOperatingSystem) -> String {
        switch system {
        case .linux, .freeBSD: "/usr/local/bin/osmates-agent"
        case .macOS: "/Library/Application Support/OSMates/OSMates Agent.app/Contents/MacOS/osmates-agent"
        case .windows: "osmates-agent"
        }
    }
}

// Contents/Resources/GuestAgents.json, which scripts/build/build-guest-agent.sh writes next to the agents.
public struct GuestAgentManifest: Codable, Hashable, Sendable {
    public struct Entry: Codable, Hashable, Sendable {
        public var system: GuestOperatingSystem
        public var architecture: String
        public var version: String
        // Relative to the manifest's folder.
        public var file: String
        public var sha256: String
        public var agentSHA256: GuestAgentBuild

        public init(
            system: GuestOperatingSystem, architecture: String, version: String, file: String, sha256: String,
            agentSHA256: GuestAgentBuild
        ) {
            self.system = system
            self.architecture = architecture
            self.version = version
            self.file = file
            self.sha256 = sha256
            self.agentSHA256 = agentSHA256
        }
    }

    public static let fileName = "GuestAgents.json"

    public var agents: [Entry]

    public init(agents: [Entry]) {
        self.agents = agents
    }

    public func validate() throws {
        for (index, entry) in agents.enumerated() {
            guard !agents[..<index].contains(where: { $0.system == entry.system }) else {
                throw GuestAgentManifestError.duplicateSystem(entry.system)
            }
            let components = entry.file.split(separator: "/", omittingEmptySubsequences: false)
            guard !entry.file.hasPrefix("/"), !components.contains(where: { $0.isEmpty || $0 == ".." }) else {
                throw GuestAgentManifestError.invalidFile(entry.file)
            }
            guard GuestAgentBuild.isSHA256(entry.sha256) else {
                throw GuestAgentManifestError.invalidDigest(entry.file)
            }
        }
    }
}

public enum GuestAgentManifestError: Error, Equatable, Sendable {
    case duplicateSystem(GuestOperatingSystem)
    case invalidFile(String)
    case invalidDigest(String)
}

extension GuestAgentManifestError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .duplicateSystem(let system): "\(GuestAgentManifest.fileName) names \(system.rawValue) twice."
        case .invalidFile(let file): "\"\(file)\" is not a path inside the app's resources."
        case .invalidDigest(let file): "The SHA-256 of \(file) is not 64 lowercase hexadecimal digits."
        }
    }
}
