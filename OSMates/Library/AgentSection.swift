import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The agent that uses a library machine, the person's way to take it and give it back, and the way back from its
// session (ADR-0077 points 9 and 10, ADR-0085). Take Control and Resume Agent are off while the machine is
// suspended (ADR-0064).
struct AgentSection: View {
    @Environment(LibraryModel.self) private var model
    @Environment(WindowRequests.self) private var requests
    @Environment(\.openWindow) private var openWindow
    let item: LibraryEntry
    let info: MachineInfo?

    var body: some View {
        if let lease = info?.control {
            Section("Agent") {
                Text(line(lease))
                    .accessibilityIdentifier("library.control.line")
                HStack {
                    if lease.isPaused {
                        Button("Resume Agent") { Task { await model.resumeAgent(of: item) } }
                            .disabled(!item.canResumeAgent)
                            .accessibilityIdentifier("library.control.resume")
                    } else {
                        Button("Take Control") { Task { await model.takeControl(of: item) } }
                            .disabled(!item.canTakeControl)
                            .accessibilityIdentifier("library.control.take")
                    }
                    Button("End Agent Session") { Task { await model.endAgentSession(of: item) } }
                        .accessibilityIdentifier("library.control.end")
                    undoButton
                    activityButton
                }
            }
        } else if info?.sessionSnapshot != nil {
            Section("Agent") {
                HStack {
                    undoButton
                    activityButton
                }
            }
        }
    }

    // What agents did with the machine, in the Agents window (ADR-0107 point 1).
    private var activityButton: some View {
        Button("Show Activity") {
            requests.requestAgents(.activity, machine: item.id)
            openWindow(id: AgentsWindow.id)
        }
        .accessibilityIdentifier("library.control.activity")
    }

    private func line(_ lease: MachineLease) -> String {
        if let since = lease.pausedSince {
            return String(
                localized:
                    "You took control at \(since.formatted(date: .omitted, time: .standard)). “\(lease.holder.name)” is paused."
            )
        }
        return String(
            localized:
                "\(lease.holder.displayName) has used this machine since \(lease.acquiredAt.formatted(date: .omitted, time: .shortened))."
        )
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
