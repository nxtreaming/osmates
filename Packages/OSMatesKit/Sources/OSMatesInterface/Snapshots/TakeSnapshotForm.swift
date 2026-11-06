import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Take Snapshot's fields: a name, the date and time by default, and memory where the machine has it (ADR-0048,
// ADR-0079). The fields only: the library's sheet adds its buttons as toolbar placements, the worker's AppKit sheet as
// bottom buttons, since a sheet the worker presents shows toolbar placements as a toolbar (probe P1).
public struct TakeSnapshotForm: View {
    @Binding private var name: String
    @Binding private var includesMemory: Bool
    private let machine: String
    private let condition: MachineCondition
    private let memorySize: UInt64?
    private let isNameTaken: Bool

    public init(
        name: Binding<String>, includesMemory: Binding<Bool>, machine: String, condition: MachineCondition,
        memorySize: UInt64? = nil, isNameTaken: Bool = false
    ) {
        _name = name
        _includesMemory = includesMemory
        self.machine = machine
        self.condition = condition
        self.memorySize = memorySize
        self.isNameTaken = isNameTaken
    }

    public var body: some View {
        let memory = MachineActions(condition).snapshotMemory
        Form {
            Section {
                TextField(
                    text: $name, prompt: Text("Date and Time", bundle: .module),
                    label: { Text("Name", bundle: .module) })
                if isNameTaken {
                    Label {
                        Text("Another snapshot of “\(machine)” has this name.", bundle: .module)
                    } icon: {
                        Image(systemName: "xmark.octagon.fill")
                            .symbolRenderingMode(.multicolor)
                    }
                }
                Toggle(isOn: memory.canInclude ? $includesMemory : .constant(false)) {
                    Text("Include Memory", bundle: .module)
                    if let memorySize, memory.canInclude {
                        Text(verbatim: Formats.size(memorySize))
                    }
                }
                .disabled(!memory.canInclude)
            } header: {
                Text("Take a snapshot of “\(machine)”", bundle: .module)
            } footer: {
                Text(verbatim: Self.note(memory: memory, includesMemory: includesMemory, condition: condition))
            }
        }
        .formStyle(.grouped)
    }

    // What reverting to the snapshot will do, which depends on what it saves.
    nonisolated static func note(
        memory: MachineActions.SnapshotMemory, includesMemory: Bool, condition: MachineCondition
    )
        -> String
    {
        guard memory.canInclude else {
            return String(localized: "The machine is off, so only its disks are saved.", bundle: .module)
        }
        if includesMemory {
            return String(
                localized: "Reverting to it returns the machine to this moment, with its apps open.", bundle: .module)
        }
        if condition.phase == .suspended {
            return String(
                localized: "Its saved memory is left out, and reverting to it starts it again from its disks.",
                bundle: .module)
        }
        if condition.isPausedByThePerson {
            return String(
                localized:
                    "The machine is paused and can’t write what it holds, so its disks are saved as after a power cut.",
                bundle: .module)
        }
        return String(
            localized: "The machine writes what it holds to its disks first, and reverting to it starts it again.",
            bundle: .module)
    }
}
