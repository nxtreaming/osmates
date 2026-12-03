import Foundation

// Where an osmatesd is in an update (ADR-0093 point 5).
public enum UpdatePhase: String, Codable, Hashable, Sendable, CaseIterable {
    case serving
    // Its bundle was replaced: it launches nothing and serves what it runs.
    case outdated
    case draining
    // Nothing it runs holds the update any more.
    case ready
    // It exits once this session ends.
    case restarting

    // The bootstrap's rule for a phase another build added (ADR-0093 point 4).
    public init(reading raw: String) {
        self = UpdatePhase(rawValue: raw) ?? .outdated
    }
}

// Which osmatesd answers, from where, and where it is in an update (ADR-0093).
public struct ServiceIdentity: Codable, Hashable, Sendable, CustomStringConvertible {
    public var build: AppBuild
    // The path of the OSMates.app it runs from.
    public var application: String
    public var processIdentifier: Int32
    public var phase: UpdatePhase

    public init(build: AppBuild, application: String, processIdentifier: Int32, phase: UpdatePhase) {
        self.build = build
        self.application = application
        self.processIdentifier = processIdentifier
        self.phase = phase
    }

    // "osmatesd 0.2.0 (1a2b3c4d) of /Applications/OSMates.app, process 512, outdated"
    public var description: String {
        "osmatesd \(build) of \(application), process \(processIdentifier), \(phase.rawValue)"
    }
}
