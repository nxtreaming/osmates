import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// When osmatesd snapshots the machine by itself, and how many it keeps (ADR-0079).
struct SnapshotPolicyPane: View {
    let model: MachineSettingsModel

    var body: some View {
        Form {
            Section {
                Toggle("Before reverting", isOn: binding(\.beforeReverting))
                Picker("While running", selection: binding(\.schedule)) {
                    Text("Never").tag(SnapshotSchedule.never)
                    Text("Every hour").tag(SnapshotSchedule.hourly)
                    Text("Every day").tag(SnapshotSchedule.daily)
                }
                Toggle("Include memory", isOn: binding(\.includesMemory))
                LabeledContent("Keep") {
                    Stepper(value: binding(\.keep), in: SnapshotPolicy.keepRange) {
                        Text("\(model.policy.keep) of each kind")
                    }
                    .accessibilityIdentifier("settings.keep")
                }
                ErrorText(error: model.error(of: .policy))
            } header: {
                Text("Automatic Snapshots")
            } footer: {
                Text(
                    "Automatic snapshots use about \(CreationText.bytes(model.automaticSnapshotsSize)). An agent’s session always begins with a snapshot of the disks, and the last 3 are kept. A machine’s first start on a new version of OSMates begins with one too, and Keep counts those."
                )
                .foregroundStyle(.secondary)
            }
            .disabled(model.configuration?.isEphemeral != false)
        }
        .formStyle(.grouped)
        .onChange(of: model.keepConfirmation) { _, confirmation in
            guard let confirmation else { return }
            Task {
                if await Confirmation.ask(
                    String(localized: "Keep \(confirmation.policy.keep) of each kind?"),
                    detail: String(
                        localized:
                            "\(confirmation.deletes) automatic snapshots of \(model.name) are deleted now. You can’t undo this action."
                    ),
                    action: String(localized: "Delete Snapshots"), style: .withoutDefault, on: NSApp.keyWindow)
                {
                    await model.confirmKeep()
                } else {
                    model.keepConfirmation = nil
                }
            }
        }
    }

    private func binding<Value>(_ path: WritableKeyPath<SnapshotPolicy, Value>) -> Binding<Value> {
        Binding(
            get: { model.policy[keyPath: path] },
            set: { value in
                var policy = model.policy
                policy[keyPath: path] = value
                Task { await model.setPolicy(policy) }
            })
    }
}
