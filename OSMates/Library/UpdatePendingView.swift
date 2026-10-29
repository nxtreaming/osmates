import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// In place of the library's detail while an update is not finished: what holds it, with its steps and reasons, and
// Finish Update… or Change…; an app that was replaced offers Relaunch only (ADR-0093 points 8 and 17).
struct UpdatePendingView: View {
    @Environment(UpdateModel.self) private var update
    @Environment(ServiceRegistration.self) private var registration

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title2.bold())
            Text(message)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let failure = update.failure, update.situation != .failed(failure) {
                Text(failure)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !update.rows.isEmpty {
                List {
                    ForEach(update.rows) { row in
                        UpdateRowView(row: row, editable: false)
                    }
                }
                .listStyle(.bordered)
            }
            HStack {
                Spacer()
                actions
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("update.pending")
    }

    private var title: String {
        switch update.situation {
        case .replaced: String(localized: "OSMates Was Updated")
        case .finishing, .bringingBack: String(localized: "Finishing the Update")
        case .needsApproval: String(localized: "OSMates Needs Your Approval")
        case .failed: String(localized: "The Update Is Not Finished")
        default: String(localized: "Finish Updating OSMates")
        }
    }

    private var message: String {
        switch update.situation {
        case .replaced:
            String(localized: "This copy of OSMates was replaced while it ran. Relaunch to use the new one.")
        case .readOnly:
            String(
                localized:
                    "OSMates runs from a disk image or a read-only volume, so it does not finish the update. Move OSMates to the Applications folder and open it from there."
            )
        case .otherCopy(let identity):
            String(
                localized:
                    "OSMates \(identity.build.version) at \(identity.application) runs the service. Open that copy to finish its update."
            )
        case .needsApproval:
            String(
                localized:
                    "Allow OSMates in System Settings > General > Login Items & Extensions. Your machines come back once it runs."
            )
        case .failed(let reason):
            reason
        case .finishing, .bringingBack:
            String(localized: "OSMates ends what you chose, then starts its new service and brings the machines back.")
        default:
            UpdateText.summary(installed: update.installedVersion, running: update.runningVersion)
        }
    }

    @ViewBuilder private var actions: some View {
        switch update.situation {
        case .replaced:
            Button("Relaunch") { update.relaunch() }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("update.relaunch")
        case .needsApproval:
            Button("Open Login Items Settings") { registration.perform(.openLoginItems) }
        case .failed:
            Button("Change…") { update.change() }
                .accessibilityIdentifier("update.change")
        case .pending:
            Button("Finish Update…") { update.change() }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("update.finishLater")
        default:
            EmptyView()
        }
    }
}
