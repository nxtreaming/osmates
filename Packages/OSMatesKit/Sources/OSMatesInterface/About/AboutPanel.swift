import AppKit
import OSMatesPresentation

// The standard About panel of the app and of each machine's worker. CFBundleVersion equals the version, so the panel
// leaves the build out, and a beta says so (ADR-0092).
@MainActor
public enum AboutPanel {
    // `name`: the worker's CFBundleName is OSMatesWorker, so it passes its display name.
    public static func show(name: String? = nil, bundle: Bundle = .main) {
        var options: [NSApplication.AboutPanelOptionKey: Any] = [
            .version: "", .applicationVersion: version(of: bundle),
        ]
        if let name {
            options[.applicationName] = name
        }
        NSApp.orderFrontStandardAboutPanel(options: options)
    }

    public nonisolated static func version(of bundle: Bundle) -> String {
        let version = bundle.releaseVersion
        return bundle.releaseStage == .beta ? String(localized: "Version \(version) beta", bundle: .module) : version
    }
}
