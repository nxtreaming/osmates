import OSMatesInterface
import OSMatesPresentation
import SwiftUI

extension View {
    // The background service's buttons in the library, the welcome on it and Settings: the registration turns it on,
    // the library reconnects, and Collect Diagnostics… opens on the library as Help's does (ADR-0232).
    func performsBackgroundServiceActions() -> some View {
        modifier(BackgroundServiceActions())
    }
}

private struct BackgroundServiceActions: ViewModifier {
    @Environment(ServiceRegistration.self) private var registration
    @Environment(LibraryModel.self) private var library
    @Environment(WindowRequests.self) private var requests
    @Environment(\.openURL) private var openURL
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.environment(
            \.backgroundService,
            BackgroundServiceHandlers(perform: perform, isRegistering: registration.isRegistering))
    }

    private func perform(_ action: BackgroundServiceAction) {
        switch action {
        case .turnOn, .registerAgain:
            Task { await registration.register() }
        case .openLoginItems:
            registration.perform(.openLoginItems)
        case .openDownloadPage:
            openURL(HelpLinks.download)
        case .reconnect:
            Task { await library.load() }
        case .collectDiagnostics:
            openWindow(id: OSMatesApp.libraryWindow)
            requests.requestDiagnostics()
        }
    }
}
