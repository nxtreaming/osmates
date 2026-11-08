import SwiftUI

// Buttons side by side while their titles fit, else one under another: a push button never wraps its title, and a
// longer language would cut it (the double-length pseudolanguage pass).
public struct ButtonRow<Content: View>: View {
    private let alignment: HorizontalAlignment
    private let content: Content

    public init(alignment: HorizontalAlignment = .leading, @ViewBuilder content: () -> Content) {
        self.alignment = alignment
        self.content = content()
    }

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                content
            }
            VStack(alignment: alignment) {
                content
            }
        }
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
    }
}
