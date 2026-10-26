import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The agent that drives a library machine, and the way back from its session (ADR-0077 points 9 and 10).
struct AgentSection: View {
    @Environment(LibraryModel.self) private var model
    let item: LibraryEntry
    let info: MachineInfo?

    var body: some View {
        if let lease = info?.control {
            Section("Agent") {
                LabeledContent("Driven By") {
                    Text(lease.isPaused ? "\(lease.holder.displayName), paused" : lease.holder.displayName)
                }
                HStack {
                    if lease.isPaused {
                        Button("Resume") { Task { await model.controlAgent(.resume, of: item) } }
                    } else {
                        Button("Pause") { Task { await model.controlAgent(.pause, of: item) } }
                    }
                    Button("End Session") { Task { await model.controlAgent(.end, of: item) } }
                    undoButton
                }
            }
        } else if info?.sessionSnapshot != nil {
            Section("Agent") {
                undoButton
            }
        }
    }

    // An NSAlert, whose Undo Session is not the default button; SwiftUI does not document which of its alert's buttons
    // answers Return (ADR-0047).
    @ViewBuilder
    private var undoButton: some View {
        if let snapshot = info?.sessionSnapshot {
            Button("Undo Agent Session…") {
                Task { await Confirmation.undoAgentSession(item, to: snapshot, info: info, in: model) }
            }
        }
    }
}
