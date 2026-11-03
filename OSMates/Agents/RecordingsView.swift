import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Agents' recorded sessions, newest first; one opens in place with Back (ADR-0107 point 10).
struct RecordingsView: View {
    @Environment(RecordingsModel.self) private var model
    @State private var selection: RecordingID?
    @FocusState private var searchFocused: Bool

    var body: some View {
        @Bindable var model = model
        Group {
            if let opened = model.opened {
                RecordingView(id: opened)
                    .id(opened)
            } else if let problem = model.problem, !model.isLoaded {
                DaemonUnavailableView(problem: problem) { await model.load() }
            } else if model.isLoaded, model.recordings.isEmpty {
                ContentUnavailableView(
                    "No Recordings", systemImage: "record.circle",
                    description: Text("Turn on Record Agent Sessions in a machine’s Settings > Agents."))
            } else {
                table
            }
        }
        .toolbar {
            if model.opened == nil {
                ToolbarItem(placement: .primaryAction) {
                    Picker("Machine", selection: $model.machine) {
                        Text("All Machines").tag(VirtualMachineID?.none)
                        ForEach(model.machines, id: \.id) { machine in
                            Text(machine.name).tag(VirtualMachineID?.some(machine.id))
                        }
                    }
                    .accessibilityIdentifier("agents.recordings.machine")
                }
            }
        }
        .searchable(text: $model.search, placement: .toolbar, prompt: Text("Search Recordings"))
        .searchFocused($searchFocused)
        .focusedSceneValue(\.find, { searchFocused = true })
        .task { await model.load() }
        .alert(
            exportTitle, isPresented: Binding(get: { model.exported != nil }, set: { if !$0 { model.exported = nil } })
        ) {
            Button("OK", role: .cancel) {}
            if let folder = model.exported?.folder {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            }
        } message: {
            Text(exportMessage)
        }
        .alert(
            isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } }),
            error: model.failure.map {
                RecoverableFailure(
                    title: String(localized: "\($0.recording.description) was not exported"), error: $0.error,
                    performing: [])
            }
        ) { _ in
            Button("OK", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: { failure in
            Text(failure.recoverySuggestion ?? "")
        }
    }

    private var table: some View {
        Table(model.visible, selection: $selection) {
            TableColumn("Machine") { summary in Text(summary.name) }
            TableColumn("Agent") { summary in Text(verbatim: summary.client.map { "“\($0)”" } ?? "") }
            TableColumn("Started") { summary in
                Text(summary.opened.formatted(date: .abbreviated, time: .shortened))
            }
            TableColumn("Ended") { summary in Text(RecordingText.ended(summary)) }
            TableColumn("Steps") { summary in Text(RecordingText.steps(summary)) }
                .width(min: 50, ideal: 60)
            TableColumn("Size") { summary in Text(RecordingText.size(summary.bytes)) }
                .width(min: 60, ideal: 80)
        }
        .contextMenu(forSelectionType: RecordingID.self) { ids in
            if let id = ids.first {
                Button("Open") { model.opened = id }
                Button("Export…") { export(id) }
                Button("Show in Finder") {
                    if let folder = model.recording(id)?.folder {
                        NSWorkspace.shared.activateFileViewerSelecting([folder])
                    }
                }
            }
        } primaryAction: { ids in
            model.opened = ids.first
        }
        .accessibilityLabel(AgentText.section(.recordings))
        .accessibilityIdentifier("agents.recordings.table")
    }

    // A new folder from the save panel, which the export writes into as `osmates recordings export` does.
    private func export(_ id: RecordingID) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = id.description
        panel.canCreateDirectories = true
        panel.message = String(localized: "The trajectory, its images, trees, casts and videos go into a new folder.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await model.export(id, to: url) }
    }

    private var exportTitle: String {
        guard let exported = model.exported else { return "" }
        return exported.problems.isEmpty
            ? String(localized: "Exported \(exported.recording.description)")
            : String(localized: "Exported \(exported.recording.description) with problems")
    }

    private var exportMessage: String {
        guard let exported = model.exported else { return "" }
        var lines = [
            String(
                localized:
                    "\(exported.steps) steps and \(exported.files) files are in \(AgentText.macPath(exported.folder.path(percentEncoded: false)))."
            )
        ]
        lines += exported.problems
        lines += exported.notes
        return lines.joined(separator: "\n")
    }
}
