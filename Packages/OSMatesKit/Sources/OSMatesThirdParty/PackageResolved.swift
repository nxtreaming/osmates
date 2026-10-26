import Foundation

// The project's Package.resolved, version 3: the Swift packages Xcode resolved and their pins.
public struct PackageResolved: Decodable, Sendable {
    public static let path = "OSMates.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"

    public struct Pin: Decodable, Hashable, Sendable {
        public var identity: String
        public var location: String
        public var state: State
    }

    public struct State: Decodable, Hashable, Sendable {
        public var revision: String?
        public var version: String?
    }

    public var version: Int
    public var pins: [Pin]

    public static func decoded(from data: Data) throws -> PackageResolved {
        let resolved = try JSONDecoder().decode(PackageResolved.self, from: data)
        guard resolved.version == 3 else { throw ThirdPartyError.missingInput("Package.resolved of version 3") }
        return resolved
    }

    public func pin(_ identity: String) -> Pin? {
        pins.first { $0.identity == identity }
    }
}
