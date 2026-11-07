import OSMatesApplication
import OSMatesInterface
import SwiftUI

// Finish Updating OSMates on the library, sized by its content (ADR-0093 point 17, probe P5).
struct UpdateSheet: View {
    var body: some View {
        FinishUpdatingView()
            .presentationSizing(.fitted)
    }
}

// The menu bar extra's title of the update, until it reads UpdateWords itself.
enum UpdateText {
    static func title(of situation: UpdateSituation) -> String {
        UpdateWords.title(of: situation)
    }
}
