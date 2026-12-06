import OSMatesPresentation
import SwiftUI

// The floating bar: the first machines' progress or page 2's wait at the leading side, then at most two extra-large
// glass capsules, the primary trailing and prominent. No divider and no background: the safe area bar's scroll edge
// effect separates it from the page (visual-design §10.1, ADR-0231).
struct WelcomeButtonBar: View {
    enum Status {
        case none
        case approval
        case creations([WelcomeCreation])
    }

    let buttons: WelcomeButtons
    let status: Status
    let primary: () -> Void
    let secondary: () -> Void
    let show: () -> Void
    @Namespace private var glass

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            // Half the window on every page, so the progress keeps its place and width whatever the buttons are.
            statusView
                .frame(maxWidth: WelcomeWindowView.width / 2, alignment: .leading)
                .layoutPriority(1)
            Spacer(minLength: 16)
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    if let button = buttons.secondary {
                        Button(action: secondary) {
                            Text(verbatim: WelcomeWords.title(of: button.action))
                        }
                        .buttonStyle(.glass)
                        .glassEffectID("secondary", in: glass)
                        .glassEffectTransition(.materialize)
                        .keyboardShortcut(button.action.isSkip ? .cancelAction : nil)
                        .disabled(!button.isEnabled)
                        .accessibilityIdentifier(button.action.isSkip ? "welcome.skip" : "welcome.secondary")
                    }
                    Button(action: primary) {
                        // The title keeps the capsule's width while the spinner shows.
                        Text(verbatim: WelcomeWords.title(of: buttons.primary.action))
                            .opacity(buttons.primary.isBusy ? 0 : 1)
                            .overlay {
                                if buttons.primary.isBusy {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                            }
                    }
                    .buttonStyle(.glassProminent)
                    .glassEffectID("primary", in: glass)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!buttons.primary.isEnabled)
                    .accessibilityLabel(Text(verbatim: WelcomeWords.title(of: buttons.primary.action)))
                    .accessibilityIdentifier("welcome.primary")
                }
            }
            .controlSize(.extraLarge)
            .fixedSize()
        }
        .scenePadding([.horizontal, .bottom])
    }

    @ViewBuilder private var statusView: some View {
        switch status {
        case .none:
            Color.clear.frame(height: 1)
        case .approval:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                WelcomeStatusText(WelcomeWords.approvalStatus)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("welcome.service.waiting")
        case .creations(let creations):
            WelcomeCreationStrip(creations: creations, show: show)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("welcome.creations")
        }
    }
}
