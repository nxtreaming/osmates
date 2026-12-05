import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// In place of the library's detail while an update is not finished: what holds it and its one action, with the rows
// of what still runs read only; an app that was replaced offers Relaunch only (ADR-0093 points 8 and 17).
public struct UpdatePendingView: View {
    @Environment(UpdateModel.self) private var update
    @Environment(ServiceRegistration.self) private var registration

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            ContentUnavailableView {
                Label {
                    Text(verbatim: UpdateWords.title(of: update.situation))
                } icon: {
                    Image(systemName: UpdateWords.symbolName(of: update.situation))
                }
            } description: {
                Text(
                    verbatim: UpdateWords.message(
                        of: update.situation, installed: update.installedVersion, running: update.runningVersion))
                if let failure = update.failure, update.situation != .failed(failure) {
                    UpdateFailureLabel(failure)
                }
            } actions: {
                action
            }
            if !update.rows.isEmpty {
                UpdateTable(editable: false)
                    .padding([.horizontal, .bottom])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("update.pending")
    }

    @ViewBuilder private var action: some View {
        switch update.situation {
        case .replaced:
            Button {
                update.relaunch()
            } label: {
                Text("Relaunch", bundle: .module)
            }
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("update.relaunch")
        case .needsApproval:
            Button {
                registration.perform(.openLoginItems)
            } label: {
                Text(verbatim: BackgroundServiceWords.title(of: .openLoginItems))
            }
            .accessibilityIdentifier("update.openLoginItems")
        case .failed:
            Button {
                update.change()
            } label: {
                Text("Change…", bundle: .module)
            }
            .accessibilityIdentifier("update.change")
        case .pending:
            Button {
                update.change()
            } label: {
                Text("Finish Update…", bundle: .module)
            }
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("update.finishLater")
        default:
            EmptyView()
        }
    }
}
