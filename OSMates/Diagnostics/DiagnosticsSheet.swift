import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// Help > Collect Diagnostics… on the library, sized by its content (ADR-0100 point 14, probe P5).
struct DiagnosticsSheet: View {
    let model: DiagnosticsModel

    var body: some View {
        DiagnosticsView(model: model)
            .presentationSizing(.fitted)
    }
}
