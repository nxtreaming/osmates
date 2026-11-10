import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Agents' recorded sessions, newest first; one opens pushed on the list, which the system's back button returns to
// (ADR-0107 point 10).
public struct RecordingsView: View {
    @Environment(RecordingsModel.self) private var model

    public init() {}

    public var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.path) {
            RecordingsList()
                .navigationDestination(for: RecordingsModel.Opened.self) { opened in
                    RecordingView(opened: opened)
                        .id(opened)
                }
        }
        .task { await model.load() }
        .alert(
            exportTitle, isPresented: Binding(get: { model.exported != nil }, set: { if !$0 { model.exported = nil } })
        ) {
            Button(role: .cancel) {
            } label: {
                Text("OK", bundle: .module)
            }
            .keyboardShortcut(.defaultAction)
            if let folder = model.exported?.folder {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                } label: {
                    Text("Show in Finder", bundle: .module)
                }
            }
        } message: {
            Text(verbatim: exportMessage)
        }
        .alert(
            isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } }),
            error: model.failure.map {
                RecoverableFailure(
                    title: String(localized: "\($0.recording.description) was not exported", bundle: .module),
                    error: $0.error, performing: [])
            }
        ) { _ in
            Button(role: .cancel) {
            } label: {
                Text("OK", bundle: .module)
            }
            .keyboardShortcut(.defaultAction)
        } message: { failure in
            Text(verbatim: failure.recoverySuggestion ?? "")
        }
    }

    // One Export… for the list and a recording: a new folder from the save panel, which the export writes into as
    // `osmates recordings export` does.
    @MainActor
    static func export(_ id: RecordingID, with model: RecordingsModel) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = id.description
        panel.canCreateDirectories = true
        panel.message = String(
            localized: "The trajectory, its images, trees, casts and videos go into a new folder.", bundle: .module)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await model.export(id, to: url) }
    }

    private var exportTitle: String {
        guard let exported = model.exported else { return "" }
        return exported.problems.isEmpty
            ? String(localized: "Exported \(exported.recording.description)", bundle: .module)
            : String(localized: "Exported \(exported.recording.description) with problems", bundle: .module)
    }

    private var exportMessage: String {
        guard let exported = model.exported else { return "" }
        let folder = GuestText.escaped(
            (exported.folder.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)
        var lines = [
            String(localized: "\(exported.steps) steps and \(exported.files) files are in \(folder).", bundle: .module)
        ]
        lines += exported.problems
        lines += exported.notes
        return lines.joined(separator: "\n")
    }
}

struct RecordingsList: View {
    @Environment(RecordingsModel.self) private var model
    @Environment(AccountModel.self) private var account: AccountModel?
    @State private var selection: RecordingID?

    var body: some View {
        Group {
            if let problem = model.problem, !model.isLoaded {
                RecordingsProblem(problem: problem) { await model.load() }
            } else {
                VStack(spacing: 0) {
                    table
                        .overlay { empty }
                    if let problem = model.problem {
                        Label {
                            Text(verbatim: Explanation(problem).description)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .symbolRenderingMode(.multicolor)
                        }
                        .font(.callout)
                        .lineLimit(1)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                RecordingsMachinePicker()
            }
        }
    }

    private var table: some View {
        @Bindable var model = model
        return Table(model.visible, selection: $selection, sortOrder: $model.sortOrder) {
            TableColumn(Text("Machine", bundle: .module), value: \.name) { summary in
                Text(verbatim: summary.name)
            }
            TableColumn(Text("Agent", bundle: .module), value: \.agent) { summary in
                Text(verbatim: summary.agent)
            }
            TableColumn(Text("Started", bundle: .module), value: \.opened) { summary in
                Text(verbatim: Formats.precise(summary.opened))
            }
            TableColumn(Text("Length", bundle: .module), value: \.length) { summary in
                Text(verbatim: RecordingWords.length(summary))
            }
            TableColumn(Text("Steps", bundle: .module), value: \.steps) { summary in
                Text(verbatim: summary.calls.map { $0.formatted() } ?? "")
            }
            .width(min: 50, ideal: 60)
            TableColumn(Text("Size", bundle: .module), value: \.bytes) { summary in
                Text(verbatim: Formats.fileSize(summary.bytes))
            }
            .width(min: 60, ideal: 80)
        }
        .contextMenu(forSelectionType: RecordingID.self) { ids in
            if let id = ids.first {
                Button {
                    model.path = [RecordingsModel.Opened(id: id)]
                } label: {
                    Text("Open", bundle: .module)
                }
                Button {
                    RecordingsView.export(id, with: model)
                } label: {
                    Text("Export…", bundle: .module)
                }
                .disabled(account?.requirement(for: .recordingExport, isOn: false) != nil)
                Button {
                    if let folder = model.recording(id)?.folder {
                        NSWorkspace.shared.activateFileViewerSelecting([folder])
                    }
                } label: {
                    Text("Show in Finder", bundle: .module)
                }
                .disabled(model.recording(id) == nil)
            }
        } primaryAction: { ids in
            if let id = ids.first {
                model.path = [RecordingsModel.Opened(id: id)]
            }
        }
        .accessibilityLabel(LibraryWords.title(of: .recordings) ?? "")
        .accessibilityIdentifier("agents.recordings.table")
    }

    // None recorded yet, or none the machine and the search keep.
    @ViewBuilder private var empty: some View {
        if model.isLoaded, model.visible.isEmpty {
            if !model.recordings.isEmpty, !model.search.isEmpty {
                ContentUnavailableView.search(text: model.search)
            } else {
                RecordingsEmpty()
            }
        }
    }
}

// Recording is a machine's setting: Settings > Agents > Record Agent Sessions (ADR-0101).
private struct RecordingsEmpty: View {
    @Environment(RecordingsModel.self) private var model
    @Environment(\.agentsHandlers) private var handlers

    var body: some View {
        ContentUnavailableView {
            Label {
                Text("No Recordings", bundle: .module)
            } icon: {
                Image(systemName: "record.circle")
            }
        } description: {
            Text("Turn on Record Agent Sessions in a machine’s settings.", bundle: .module)
        } actions: {
            if let machine = model.machine, handlers.machines.contains(where: { $0.id == machine }) {
                Button {
                    handlers.openSettings(machine)
                } label: {
                    Text("Open Machine Settings…", bundle: .module)
                }
            } else if !handlers.machines.isEmpty {
                Menu {
                    ForEach(handlers.machines, id: \.id) { machine in
                        Button {
                            handlers.openSettings(machine.id)
                        } label: {
                            Text(verbatim: machine.name)
                        }
                    }
                } label: {
                    Text("Open Machine Settings…", bundle: .module)
                }
                .fixedSize()
            }
        }
        .accessibilityIdentifier("agents.recordings.empty")
    }
}

private struct RecordingsProblem: View {
    let problem: any Error
    let retry: () async -> Void

    var body: some View {
        let explanation = Explanation(problem)
        ContentUnavailableView {
            Label {
                Text("Recordings Can’t Be Read", bundle: .module)
            } icon: {
                Image(systemName: ExplanationView.symbolName(of: explanation.kind))
                    .symbolRenderingMode(.multicolor)
            }
        } description: {
            Text(verbatim: explanation.problem.description)
            if let suggestion = explanation.suggestion {
                Text(verbatim: suggestion)
            }
        } actions: {
            Button {
                Task { await retry() }
            } label: {
                Text("Try Again", bundle: .module)
            }
        }
    }
}

struct RecordingsMachinePicker: View {
    @Environment(RecordingsModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Picker(selection: $model.machine) {
            Text(verbatim: MachineFilterWords.allMachines).tag(VirtualMachineID?.none)
            ForEach(model.machines, id: \.id) { machine in
                Text(verbatim: machine.name).tag(VirtualMachineID?.some(machine.id))
            }
        } label: {
            Label(MachineFilterWords.machine, systemImage: "desktopcomputer")
        }
        .help(String(localized: "Show one machine’s recordings", bundle: .module))
        .accessibilityIdentifier("agents.recordings.machine")
    }
}
