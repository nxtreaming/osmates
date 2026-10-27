import OSMatesPresentation
import SwiftUI

// The end of the library's sidebar in a beta: the version and what doesn't work yet (ADR-0092).
struct BetaFooter: View {
    static let isShown = Bundle.main.releaseStage == .beta
    private let version = Bundle.main.releaseVersion

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("OSMates \(version) beta")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("library.betaFooter")
            Link("Known Issues", destination: HelpCommands.knownIssues)
                .accessibilityIdentifier("library.knownIssues")
        }
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.vertical, 8)
    }
}
