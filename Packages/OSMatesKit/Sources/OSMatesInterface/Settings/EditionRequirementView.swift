import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The footer of a control the edition leaves out: what it needs, and the refusal's See Plans and Account Settings…;
// no badge and no price (ADR-0164 point 13).
public struct EditionRequirementView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.openSettings) private var openSettings
    @Environment(SettingsNavigation.self) private var settings: SettingsNavigation?
    private let requirement: EditionRequirement
    private let identifier: String

    public init(_ requirement: EditionRequirement, identifier: String) {
        self.requirement = requirement
        self.identifier = identifier
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: EditionWords.requires(requirement.feature))
                .foregroundStyle(.primary)
                .accessibilityIdentifier("\(identifier).requirement")
            ButtonRow {
                ForEach(requirement.actions, id: \.self) { action in
                    Button(action.title()) { perform(action) }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("\(identifier).\(action.kind.rawValue)")
                }
            }
        }
    }

    private func perform(_ action: RecoveryAction) {
        switch action {
        case .openPage(let link): openURL(link.url)
        case .accountSettings: showAccount()
        default: break
        }
    }

    // Every window that shows this has the app's navigation; a view drawn alone opens Settings where it was.
    private func showAccount() {
        if let settings {
            settings.show(.account, with: openSettings)
        } else {
            openSettings()
        }
    }
}
