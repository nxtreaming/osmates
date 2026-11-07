import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The fields the machine's window shares, with this sheet's buttons as toolbar placements (probe P1).
struct TakeSnapshotSheet: View {
    let model: SnapshotsModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var includesMemory: Bool

    init(model: SnapshotsModel) {
        self.model = model
        _includesMemory = State(initialValue: MachineActions(model.condition).snapshotMemory.includesByDefault)
    }

    var body: some View {
        TakeSnapshotForm(
            name: $name, includesMemory: $includesMemory, machine: model.name, condition: model.condition,
            memorySize: model.memorySize, isNameTaken: isNameTaken
        )
        .frame(minWidth: 380, idealWidth: 440)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(String(localized: "Cancel", bundle: .module)) { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(String(localized: "Take Snapshot", bundle: .module)) {
                    let name = trimmed.isEmpty ? nil : trimmed
                    let memory = includesMemory && MachineActions(model.condition).snapshotMemory.canInclude
                    dismiss()
                    Task { await model.takeSnapshot(named: name, includingMemory: memory) }
                }
                .disabled(isNameTaken || !model.canTakeSnapshot)
                .accessibilityIdentifier("takeSnapshot.take")
            }
        }
    }

    private var trimmed: String {
        name.trimmingCharacters(in: .whitespaces)
    }

    private var isNameTaken: Bool {
        !trimmed.isEmpty && model.isNameInUse(trimmed)
    }
}
