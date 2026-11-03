import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Finish Updating OSMates: what the earlier osmatesd still runs, and what happens to each (ADR-0093 point 17).
struct UpdateSheet: View {
    @Environment(UpdateModel.self) private var update

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Finish Updating OSMates")
                .font(.title2.bold())
            Text(UpdateText.summary(installed: update.installedVersion, running: update.runningVersion))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List {
                ForEach(update.rows) { row in
                    UpdateRowView(row: row)
                }
            }
            .listStyle(.bordered)
            .frame(minHeight: 160)
            .accessibilityLabel("Machines and Jobs")
            HStack {
                Spacer()
                Button("Later") { update.later() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("update.later")
                Button("Finish Update") { Task { await update.finish() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!update.canFinish)
                    .accessibilityIdentifier("update.finish")
            }
        }
        .padding(20)
        .frame(width: 580, height: 440)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("update.sheet")
    }
}

// A machine, a job or a creation: its state, the pop-up of its choices or why it has none, and its step once the
// update finishes.
struct UpdateRowView: View {
    @Environment(UpdateModel.self) private var update
    let row: UpdateModel.Row
    var editable = true

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                Text(UpdateText.state(of: row))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let note = row.reason ?? row.why {
                    Text(note)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if editable, !row.choices.isEmpty, row.step == .holds || row.step == .failed {
                Picker("What happens", selection: choice) {
                    ForEach(row.choices, id: \.self) { choice in
                        Text(UpdateText.label(of: choice)).tag(choice)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("update.choice.\(row.id)")
            } else if let step = UpdateText.progress(of: row.step) {
                Text(step)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("update.row.\(row.id)")
    }

    private var choice: Binding<UpdateChoice> {
        Binding(
            get: { row.choice ?? row.choices.first ?? .wait },
            set: { update.choose($0, for: row.id) })
    }
}

// The update's words, which the sheet, the library's view and the menu bar extra share.
enum UpdateText {
    static func title(of situation: UpdateSituation) -> String {
        switch situation {
        case .replaced: String(localized: "OSMates Was Updated")
        case .finishing, .bringingBack: String(localized: "Finishing the Update")
        case .needsApproval: String(localized: "OSMates Needs Your Approval")
        case .failed: String(localized: "The Update Is Not Finished")
        default: String(localized: "Finish Updating OSMates")
        }
    }

    static func summary(installed: String?, running: String?) -> String {
        guard let installed, let running else {
            return String(localized: "OSMates was updated. Choose what happens to what still runs.")
        }
        return String(
            localized:
                "OSMates \(installed) is installed, and version \(running) still runs these machines and jobs. Choose what happens to each; the machines you suspend or shut down come back once the update is finished."
        )
    }

    static func label(of choice: UpdateChoice) -> String {
        switch choice {
        case .suspend: String(localized: "Suspend")
        case .shutDown: String(localized: "Shut Down")
        case .wait: String(localized: "Wait")
        case .cancel: String(localized: "Cancel")
        }
    }

    static func state(of row: UpdateModel.Row) -> String {
        switch row.kind {
        case .foreignMachine:
            String(localized: "\(machineState(row.state)) in OSMates \(row.build ?? "")")
        case .machine:
            machineState(row.state)
        default:
            row.state
        }
    }

    private static func machineState(_ raw: String) -> String {
        switch VirtualMachineState(rawValue: raw) {
        case .starting: String(localized: "Starting")
        case .running: String(localized: "Running")
        case .paused: String(localized: "Paused")
        case .stopping: String(localized: "Shutting Down")
        case .stopped: String(localized: "Stopped")
        case .failed: String(localized: "Failed")
        case .suspended: String(localized: "Suspended")
        case nil: raw
        }
    }

    static func progress(of step: UpdateStep) -> String? {
        switch step {
        case .holds: nil
        case .suspending: String(localized: "Suspending…")
        case .shuttingDown: String(localized: "Shutting down…")
        case .cancelling: String(localized: "Cancelling…")
        case .suspended: String(localized: "Suspended")
        case .stopped: String(localized: "Shut down")
        case .ended: String(localized: "Ended")
        case .paused: String(localized: "Goes on after the update")
        case .failed: String(localized: "Failed")
        }
    }
}
