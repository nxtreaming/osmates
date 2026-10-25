import AppKit
import OSMatesApplication

// Opens the OSMates.app osmatesd runs from, without bringing it forward, so that it asks the person (ADR-0077 point 7).
public struct WorkspaceAppPresenter: ApprovalPresenter {
    private let application: URL

    public init(application: URL) {
        self.application = application
    }

    public func openApp() async {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        _ = try? await NSWorkspace.shared.openApplication(at: application, configuration: configuration)
    }
}
