import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Every machine the trail knows, deleted ones and throwaway clones among them, read only when the sheet opens.
struct OtherMachineSheet: View {
    @Environment(ActivityModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var machines: [AuditedMachine]?
    @State private var problem: (any Error)?
    @State private var selection: VirtualMachineID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Show Another Machine’s Records")
                .font(.headline)
            Group {
                if let machines {
                    Table(machines, selection: $selection) {
                        TableColumn("Names") { machine in Text(machine.names.joined(separator: ", ")) }
                        TableColumn("Created") { machine in Text(machine.created ?? "") }
                        TableColumn("Deleted") { machine in Text(machine.deleted ?? "") }
                        TableColumn("Records") { machine in Text(machine.records.formatted()) }
                    }
                    .accessibilityLabel("Machines")
                    .accessibilityIdentifier("agents.activity.otherMachines")
                } else if let problem {
                    Text(Explanation(problem).description)
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minHeight: 260)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Show") {
                    if let machine = machines?.first(where: { $0.id == selection }) {
                        model.show(machine: machine.id, names: Set(machine.names))
                    }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection == nil)
            }
        }
        .padding(20)
        .frame(width: 640, height: 420)
        .task {
            do {
                machines = try await model.otherMachines()
            } catch {
                problem = error
            }
        }
    }
}
