import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// The cloud client that comes first, with its own window so the library stays usable; closing the window answers
// nothing, and it closes itself once no client waits (ADR-0194).
struct CloudConsentWindow: View {
    static let id = "cloud-client"
    static let links = "cloud-client/"

    @Environment(CloudConsentsModel.self) private var consents
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if let current = consents.current {
                CloudConsentView(current, others: consents.pending.count - 1) { allow in
                    await consents.answer(current, allow: allow)
                }
                .id(current.id)
                .navigationTitle(CloudConsentView.title(of: current))
            } else {
                ContentUnavailableView(
                    String(localized: "No cloud client is waiting"), systemImage: "checkmark.circle")
            }
        }
        .onChange(of: consents.current == nil, initial: true) { _, answered in
            if answered {
                dismissWindow(id: Self.id)
            }
        }
        .handlesExternalEvents(preferring: [Self.links], allowing: [Self.links])
        .onOpenURL { url in
            if consents.open(url) {
                openWindow(id: Self.id)
            }
        }
    }
}
