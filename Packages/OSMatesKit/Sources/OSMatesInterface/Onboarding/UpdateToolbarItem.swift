import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// What the Update item offers: an installed update to finish first, else the release Sparkle installs (ADR-0240).
public enum UpdateCall: Equatable, Sendable {
    case install(ReleaseOffer)
    case finish

    public init?(available: ReleaseOffer?, canFinish: Bool) {
        if canFinish {
            self = .finish
        } else if let available {
            self = .install(available)
        } else {
            return nil
        }
    }

    public var title: String {
        switch self {
        case .install: String(localized: "Update", bundle: .module)
        case .finish: String(localized: "Finish Updating…", bundle: .module)
        }
    }

    public var help: String {
        switch self {
        case .install(let release): UpdateWords.available(release)
        case .finish: String(localized: "Machines can’t start until you finish the update.", bundle: .module)
        }
    }
}

public struct UpdateToolbarItem: ToolbarContent {
    @Environment(SoftwareUpdater.self) private var updater: SoftwareUpdater?
    @Environment(UpdateModel.self) private var update: UpdateModel?

    public init() {}

    public var body: some ToolbarContent {
        if let call = UpdateCall(available: updater?.available, canFinish: update?.canFinish ?? false) {
            // Flexible: in the Welcome, which shows no title, a primary action otherwise sits right after Back.
            ToolbarSpacer(.flexible, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                Button {
                    switch call {
                    case .install: updater?.checkForUpdates()
                    case .finish: update?.change()
                    }
                } label: {
                    Label(call.title, systemImage: "arrow.down.circle")
                }
                .labelStyle(.titleAndIcon)
                .buttonStyle(.glass)
                .disabled(call != .finish && updater?.canCheckForUpdates != true)
                .help(call.help)
                .accessibilityIdentifier("toolbar.update")
            }
            // On macOS 27 the spacer alone leaves the item in the machine actions' glass group (ADR-0240 point 6).
            .sharedBackgroundVisibility(.hidden)
            .visibilityPriority(.high)
        }
    }
}
