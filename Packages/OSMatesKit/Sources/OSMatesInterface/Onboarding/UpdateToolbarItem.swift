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

// The library's and the Welcome's Update item, trailing in a glass group of its own, present only while there is
// something to do (ADR-0240). On macOS 27 the spacer alone leaves it in the machine actions' group; without the shared
// background it takes the glass button's own.
public struct UpdateToolbarItem: ToolbarContent {
    @Environment(SoftwareUpdater.self) private var updater: SoftwareUpdater?
    @Environment(UpdateModel.self) private var update: UpdateModel?

    public init() {}

    public var body: some ToolbarContent {
        if let call = UpdateCall(available: updater?.available, canFinish: update?.canFinish ?? false) {
            ToolbarSpacer(.fixed, placement: .primaryAction)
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
            .sharedBackgroundVisibility(.hidden)
            .visibilityPriority(.high)
        }
    }
}
