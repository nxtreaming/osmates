import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// Help > Acknowledgments over the bundle's own Acknowledgments folder (ADR-0087).
struct AcknowledgmentsWindow: View {
    static let id = "acknowledgments"

    @State private var model = AcknowledgmentsModel(
        folder: Bundle.main.resourceURL?.appending(path: "Acknowledgments") ?? URL(filePath: "/"))

    var body: some View {
        AcknowledgmentsView(model: model)
            .onAppear { model.load() }
    }
}
