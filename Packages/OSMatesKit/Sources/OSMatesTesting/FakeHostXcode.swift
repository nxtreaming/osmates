import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The Mac's Xcode 27.1 at /Applications/Xcode.app; other paths have none until `install` puts one there.
public final class FakeHostXcode: HostXcode {
    public static let installed = XcodeApp(path: "/Applications/Xcode.app", version: "27.1", build: "27A9275")

    private let state: Mutex<(apps: [String: XcodeApp], refusals: [String: MachineRequestProblem.Reason], asked: Int)>

    public init(_ apps: [XcodeApp] = [installed]) {
        state = Mutex((Dictionary(uniqueKeysWithValues: apps.map { ($0.path, $0) }), [:], 0))
    }

    public func install(_ app: XcodeApp) {
        state.withLock { $0.apps[app.path] = app }
    }

    public func remove(_ path: String) {
        state.withLock { $0.apps[path] = nil }
    }

    // As an app at the path that is not Xcode as Apple signed it.
    public func refuse(_ path: String, with reason: MachineRequestProblem.Reason) {
        state.withLock { $0.refusals[path] = reason }
    }

    public var asked: Int {
        state.withLock { $0.asked }
    }

    public func xcode(at path: String) async throws -> XcodeApp {
        try state.withLock { state in
            state.asked += 1
            if let reason = state.refusals[path] { throw reason }
            guard let found = state.apps[path] else { throw MachineRequestProblem.Reason.xcodeMissing(path) }
            return found
        }
    }
}
