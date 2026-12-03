import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Each control sends only its own snapshot policy field, preserving concurrent changes (ADR-0079).
struct SnapshotPolicyPane: View {
    let model: MachineSettingsModel

    var body: some View {
        let policy = model.policy
        Form {
            Section {
                Toggle(
                    isOn: Binding(
                        get: { policy.beforeReverting },
                        set: { on in Task { await model.setBeforeReverting(on) } })
                ) {
                    Text(MachineSettingsItem.snapshotsBeforeReverting.title)
                }
                .accessibilityIdentifier("settings.beforeReverting")
                .settingsItem(.snapshotsBeforeReverting)
                Picker(
                    selection: Binding(
                        get: { policy.schedule },
                        set: { schedule in Task { await model.setSchedule(schedule) } })
                ) {
                    Text("Never", bundle: .module).tag(SnapshotSchedule.never)
                    Text("Every Hour", bundle: .module).tag(SnapshotSchedule.hourly)
                    Text("Every Day", bundle: .module).tag(SnapshotSchedule.daily)
                } label: {
                    Text(MachineSettingsItem.snapshotSchedule.title)
                }
                .accessibilityIdentifier("settings.schedule")
                .settingsItem(.snapshotSchedule)
                Toggle(
                    isOn: Binding(
                        get: { policy.includesMemory },
                        set: { on in Task { await model.setIncludesMemory(on) } })
                ) {
                    Text(MachineSettingsItem.snapshotsIncludeMemory.title)
                }
                .accessibilityIdentifier("settings.includesMemory")
                .settingsItem(.snapshotsIncludeMemory)
                LabeledContent {
                    Stepper(
                        value: Binding(get: { policy.keep }, set: { keep in Task { await model.setKeep(keep) } }),
                        in: SnapshotPolicy.keepRange
                    ) {
                        Text(verbatim: MachineSettingsWords.keepCount(policy.keep))
                    }
                    .accessibilityIdentifier("settings.keep")
                } label: {
                    Text(MachineSettingsItem.snapshotsKeep.title)
                }
                .settingsItem(.snapshotsKeep)
                SettingProblem(model.error(of: .policy))
            } header: {
                Text("Automatic Snapshots", bundle: .module)
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if model.configuration?.isEphemeral == true {
                        Text("A temporary machine takes no automatic snapshots.", bundle: .module)
                    }
                    Text(verbatim: MachineSettingsWords.automaticSnapshots(size: model.automaticSnapshotsSize))
                }
                .foregroundStyle(.primary)
            }
            .disabled(model.configuration?.isEphemeral != false)
        }
        .formStyle(.grouped)
        .alert(
            Text(verbatim: MachineSettingsWords.keepQuestion(model.keepConfirmation?.keep ?? policy.keep)),
            isPresented: Binding(
                get: { model.keepConfirmation != nil }, set: { if !$0 { model.keepConfirmation = nil } }),
            presenting: model.keepConfirmation
        ) { confirmation in
            Button(role: .destructive) {
                Task { await model.confirmKeep(confirmation) }
            } label: {
                Text("Delete Snapshots", bundle: .module)
            }
            Button(role: .cancel) {
            } label: {
                Text("Cancel", bundle: .module)
            }
        } message: { confirmation in
            Text(verbatim: MachineSettingsWords.keepConsequence(deletes: confirmation.deletes, of: model.name))
        }
    }
}
