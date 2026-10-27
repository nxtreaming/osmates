import Foundation
import OSMatesDomain

// What a process read of its own build when it started (ADR-0093 point 1).
public enum OwnBuild: Hashable, Sendable {
    case build(AppBuild)
    // The app at its launch path changed while it read it, or its own code is not there.
    case replaced

    public var build: AppBuild? {
        if case .build(let build) = self { build } else { nil }
    }

    // What every message of this process carries.
    public var signature: String {
        build?.signature ?? AppBuild.replacedSignature
    }
}

// The OSMates.app a process runs from, and whether an update replaced it (ADR-0093 points 1 and 2).
public protocol InstalledApp: Sendable {
    // The app's bundle: the app's own, three folders above osmatesd, osmates and the worker.
    var launchPath: URL { get }
    var own: OwnBuild { get }
    // The app at the launch path has another signature than this process's build, or this process's code is not
    // under that path any more.
    func isReplaced() async -> Bool
    // The build at the launch path now; nil while nothing can be read there.
    func onDisk() -> AppBuild?
    var isOnReadOnlyVolume: Bool { get }
}
