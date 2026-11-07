import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// One field: Return renames, Escape cancels, a name another snapshot has shows under it (ADR-0155 point 10).
struct RenameSnapshotSheet: View {
    let model: SnapshotsModel
    let snapshot: SnapshotRecord
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @FocusState private var focused: Bool

    init(model: SnapshotsModel, snapshot: SnapshotRecord) {
        self.model = model
        self.snapshot = snapshot
        _name = State(initialValue: snapshot.name)
    }

    var body: some View {
        Form {
            Section {
                TextField(text: $name, label: { Text("Name", bundle: .module) })
                    .focused($focused)
                    .accessibilityIdentifier("renameSnapshot.name")
                if let problem {
                    Label {
                        Text(verbatim: problem)
                    } icon: {
                        Image(systemName: "xmark.octagon.fill")
                            .symbolRenderingMode(.multicolor)
                    }
                    .accessibilityIdentifier("renameSnapshot.problem")
                }
            } header: {
                Text("Rename “\(snapshot.name)”", bundle: .module)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 380, idealWidth: 440)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(String(localized: "Cancel", bundle: .module)) { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(String(localized: "Rename", bundle: .module)) {
                    let name = trimmed
                    dismiss()
                    Task { await model.rename(snapshot, to: name) }
                }
                .disabled(trimmed.isEmpty || problem != nil)
                .accessibilityIdentifier("renameSnapshot.rename")
            }
        }
        .onAppear { focused = true }
    }

    private var trimmed: String {
        name.trimmingCharacters(in: .whitespaces)
    }

    private var problem: String? {
        Self.problem(with: trimmed, of: snapshot, in: model)
    }

    // What keeps a name from being taken: another snapshot of the machine has it, or it is too long.
    static func problem(with name: String, of snapshot: SnapshotRecord, in model: SnapshotsModel) -> String? {
        if model.isNameInUse(name, besides: snapshot.id) {
            return String(localized: "Another snapshot of “\(model.name)” has this name.", bundle: .module)
        }
        if name.count > SnapshotRecord.maximumNameLength {
            return String(
                localized: "A name has at most \(SnapshotRecord.maximumNameLength) characters.", bundle: .module)
        }
        return nil
    }
}
