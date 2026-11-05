import SwiftUI

// A grouped form's secondary text is below 4.5:1 in the macOS 27 audit (ADR-0047 point 16).
extension LabeledContent where Label == Text, Content == Text {
    init(_ titleKey: LocalizedStringKey, readable value: some StringProtocol) {
        self.init {
            Text(value).foregroundStyle(.primary)
        } label: {
            Text(titleKey)
        }
    }
}
