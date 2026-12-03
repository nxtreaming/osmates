import AppKit
import OSMatesApplication

// Opens the OSMates.app osmatesd runs from, without bringing it forward, so that it asks the person (ADR-0077 point 7)
// or tells them (ADR-0110 point 3).
public struct WorkspaceAppPresenter: ApprovalPresenter, NoticePresenter {
    private let application: URL

    public init(application: URL) {
        self.application = application
    }

    // Launch Services hands an open of the app to a running copy at another path, which can't read this osmatesd's
    // questions when it is another build, so that copy gets an instance of its own. A copy at this path is brought
    // forward, as an earlier build an update replaced is (ADR-0093 point 5).
    public func openApp() async {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        configuration.createsNewApplicationInstance = Self.needsOwnInstance(
            of: application, running: running.compactMap(\.bundleURL))
        _ = try? await NSWorkspace.shared.openApplication(at: application, configuration: configuration)
    }

    static func needsOwnInstance(of application: URL, running: [URL]) -> Bool {
        !running.isEmpty
            && !running.contains { UpdateTransition.isSamePath(application.path(percentEncoded: false), $0) }
    }

    private var running: [NSRunningApplication] {
        Bundle(url: application)?.bundleIdentifier.map(NSRunningApplication.runningApplications(withBundleIdentifier:))
            ?? []
    }

    // A hidden open of an app that runs would hide the person's windows.
    public func openAppHidden() async {
        guard let identifier = Bundle(url: application)?.bundleIdentifier,
            NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty
        else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.hides = true
        configuration.addsToRecentItems = false
        _ = try? await NSWorkspace.shared.openApplication(at: application, configuration: configuration)
    }
}
