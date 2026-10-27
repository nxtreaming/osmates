import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The app a process runs from, which a test replaces as an update does (ADR-0093).
public final class FakeInstalledApp: InstalledApp {
    private struct State {
        var onDisk: AppBuild?
        var isReadOnly = false
        var codeMoved = false
    }

    public let launchPath: URL
    public let own: OwnBuild
    private let state: Mutex<State>

    public init(
        launchPath: URL = URL(filePath: "/Applications/OSMates.app"), own: OwnBuild = .build(FakeInstalledApp.a)
    ) {
        self.launchPath = launchPath
        self.own = own
        state = Mutex(State(onDisk: own.build))
    }

    public static let a = AppBuild(version: "0.2.0", signature: "aaaa1111", engine: "e1")
    public static let b = AppBuild(version: "0.2.99", signature: "bbbb2222", engine: "e1")

    // Another build at the launch path, or none while it is swapped.
    public func replace(with build: AppBuild?) {
        state.withLock { $0.onDisk = build }
    }

    public var isOnReadOnlyVolume: Bool {
        get { state.withLock { $0.isReadOnly } }
        set { state.withLock { $0.isReadOnly = newValue } }
    }

    public func isReplaced() async -> Bool {
        guard let build = own.build else { return true }
        return state.withLock { $0.onDisk != build || $0.codeMoved }
    }

    public func onDisk() -> AppBuild? {
        state.withLock { $0.onDisk }
    }
}
