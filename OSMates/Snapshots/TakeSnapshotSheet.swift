import OSMatesPresentation
import SwiftUI

// A name, the date by default, and memory, on while the machine runs, as the machine window's sheet has them
// (ADR-0048, ADR-0079).
struct TakeSnapshotSheet: View {
    let model: SnapshotsModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var includesMemory = false

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name, prompt: Text("Date and time"))
                    .accessibilityIdentifier("takeSnapshot.name")
                if isNameInUse {
                    Text("Another snapshot of \(model.name) has this name.")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Toggle(isOn: $includesMemory) {
                    Text(
                        "Include memory, so the machine resumes where it was (\(CreationText.size(options.memorySize)))"
                    )
                }
                .disabled(!options.canIncludeMemory)
                .accessibilityIdentifier("takeSnapshot.memory")
                if !options.canIncludeMemory {
                    Text("Memory is saved only while the machine runs or is suspended.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Take a snapshot of \(model.name)")
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Take Snapshot") {
                    let name = trimmed.isEmpty ? nil : trimmed
                    let memory = includesMemory && options.canIncludeMemory
                    dismiss()
                    Task { await model.takeSnapshot(named: name, includingMemory: memory) }
                }
                .disabled(isNameInUse)
                .accessibilityIdentifier("takeSnapshot.take")
            }
        }
        .onAppear { includesMemory = options.includesMemoryByDefault }
    }

    private var options: SnapshotsModel.TakeOptions {
        model.takeOptions
    }

    private var trimmed: String {
        name.trimmingCharacters(in: .whitespaces)
    }

    private var isNameInUse: Bool {
        !trimmed.isEmpty && model.isNameInUse(trimmed)
    }
}
