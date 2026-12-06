import Foundation

// Where a copy of OSMates runs from (ADR-0213). On a mounted disk image or another read-only volume, or translocated by
// Gatekeeper to a read-only place that goes away, osmatesd cannot be registered and Sparkle cannot replace the app, so
// the copy has to be moved to Applications in Finder, which alone ends translocation.
public struct AppLocation: Hashable, Sendable {
    // Gatekeeper runs a translocated copy from <temporary folder>/AppTranslocation/<UUID>/d/<name>.app.
    static let translocationFolder = "AppTranslocation"

    public var path: String
    public var isOnReadOnlyVolume: Bool

    public init(path: String, isOnReadOnlyVolume: Bool) {
        self.path = path
        self.isOnReadOnlyVolume = isOnReadOnlyVolume
    }

    public var isTranslocated: Bool {
        (path as NSString).pathComponents.contains(Self.translocationFolder)
    }

    public var mustMove: Bool {
        isOnReadOnlyVolume || isTranslocated
    }

    // An app found at the top of a mounted volume, as a disk image holds OSMates.
    public struct Copy: Hashable, Sendable {
        public var path: String
        public var identifier: String?
        public var build: String?

        public init(path: String, identifier: String?, build: String?) {
            self.path = path
            self.identifier = identifier
            self.build = build
        }
    }

    // What Show in Finder selects: the copy Gatekeeper translocated from, an app with this copy's identifier and build
    // outside its temporary folder, or this copy when no volume holds one (ADR-0236 point 15).
    public func original(among copies: [Copy], identifier: String?, build: String?) -> String {
        guard let identifier, let build else { return path }
        let original = copies.first { copy in
            copy.identifier == identifier && copy.build == build
                && !AppLocation(path: copy.path, isOnReadOnlyVolume: true).isTranslocated
        }
        return original?.path ?? path
    }
}
