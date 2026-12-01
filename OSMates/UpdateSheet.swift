import OSMatesInterface
import SwiftUI

// Finish Updating OSMates on the library, sized by its content (ADR-0093 point 17).
struct UpdateSheet: View {
    var body: some View {
        FinishUpdatingView()
            .presentationSizing(.fitted)
    }
}
