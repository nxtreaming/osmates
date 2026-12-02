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
}
