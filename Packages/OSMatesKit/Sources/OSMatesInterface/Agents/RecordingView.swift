import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A recording pushed on Recordings: its header and problems, its steps, and the selected step's screen, video or
// output. Quick Look's copies go when it closes (ADR-0107 points 10 and 13).
public struct RecordingView: View {
    // The temporary folder is the person's, which other apps share.
    public static let quickLookFolder = URL.temporaryDirectory.appending(
        path: Bundle.main.bundleIdentifier ?? "com.osmates.OSMates", directoryHint: .isDirectory
    ).appending(path: "Recording Screens", directoryHint: .isDirectory)

    let opened: RecordingsModel.Opened
    @Environment(RecordingsModel.self) private var recordings
    @Environment(AccountModel.self) private var account: AccountModel?
    @Environment(\.agentsHandlers) private var handlers
    @State private var model: RecordingModel?
    @State private var selection: RecordingModel.Step.ID?

    public init(opened: RecordingsModel.Opened) {
        self.opened = opened
    }

    public var body: some View {
        Group {
            if let model {
                if let problem = model.problem, model.export == nil {
                    ContentUnavailableView {
                        Label {
                            Text("The Recording Can’t Be Read", bundle: .module)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .symbolRenderingMode(.multicolor)
                        }
                    } description: {
                        Text(verbatim: Explanation(problem).description)
                    } actions: {
                        Button {
                            Task { await model.load() }
                        } label: {
                            Text("Try Again", bundle: .module)
                        }
                    }
                } else if model.export == nil {
                    ProgressView {
                        Text("Reading the recording…", bundle: .module)
                    }
                } else {
                    content(model)
                }
            } else {
                ProgressView()
                    .accessibilityLabel(Text("Loading the Recording", bundle: .module))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    RecordingsView.export(opened.id, with: recordings)
                } label: {
                    Label {
                        Text("Export…", bundle: .module)
                    } icon: {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
                .disabled(exportRequirement != nil)
                .help(
                    exportRequirement == nil
                        ? String(localized: "Save the recording as a folder others can read", bundle: .module)
                        : EditionWords.requires(.recordingExport)
                )
                .accessibilityIdentifier("agents.recording.export")
            }
        }
        .task(id: opened) {
            guard let model = handlers.recording(opened.id) else { return }
            self.model = model
            await model.load()
            selection =
                opened.step.flatMap { step in model.steps.first { $0.id == step }?.id }
                ?? model.steps.first { !$0.isSystem }?.id ?? model.steps.first?.id
        }
        .onDisappear { model?.close() }
        .task { await account?.refresh() }
    }

    // Viewing is in every edition; the export is Pro's (ADR-0164 point 12).
    private var exportRequirement: EditionRequirement? {
        account?.requirement(for: .recordingExport, isOn: false)
    }

    private func content(_ model: RecordingModel) -> some View {
        VStack(spacing: 0) {
            RecordingHeader(model: model)
            HSplitView {
                RecordingSteps(model: model, selection: $selection)
                    .frame(minWidth: 260, idealWidth: 420)
                Group {
                    if let step = model.steps.first(where: { $0.id == selection }) {
                        StepPane(model: model, step: step)
                            .id(step.id)
                    } else {
                        ContentUnavailableView {
                            Label {
                                Text("No Step Selected", bundle: .module)
                            } icon: {
                                Image(systemName: "list.number")
                            }
                        }
                    }
                }
                .frame(minWidth: 200, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

private struct RecordingHeader: View {
    let model: RecordingModel

    var body: some View {
        Form {
            Section {
                let problems = model.export?.problems ?? []
                if !problems.isEmpty || model.isOpen {
                    ForEach(problems, id: \.self) { problem in
                        Label {
                            Text(verbatim: problem)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .symbolRenderingMode(.multicolor)
                        }
                    }
                    if model.isOpen {
                        Button {
                            Task { await model.load() }
                        } label: {
                            Text("Reload", bundle: .module)
                        }
                        .help(String(localized: "Read the steps recorded since it opened", bundle: .module))
                    }
                }
                if let machine = model.machine {
                    ReadableRow(Text("Machine", bundle: .module), value: machine.name)
                    ReadableRow(Text("System", bundle: .module), value: LibraryWords.system(machine.system))
                    ReadableRow(Text("Engine", bundle: .module), value: LibraryWords.engine(machine.engine))
                }
                ReadableRow(
                    Text("Agent", bundle: .module),
                    value: model.export.map { RecordingWords.agent($0.document.agent) } ?? "")
                ReadableRow(Text("Session", bundle: .module), value: model.export?.document.sessionID ?? "")
                ReadableRow(Text("Span", bundle: .module), value: RecordingWords.span(model.opened, model.closed?.date))
                ReadableRow(Text("Ended Because", bundle: .module), value: RecordingWords.reason(model.closed?.reason))
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
        .accessibilityIdentifier("agents.recording.header")
    }
}

private struct RecordingSteps: View {
    let model: RecordingModel
    @Binding var selection: RecordingModel.Step.ID?

    var body: some View {
        Table(model.steps, selection: $selection) {
            TableColumn(Text("Step", bundle: .module)) { step in Text(verbatim: step.id.formatted()) }
                .width(min: 30, ideal: 36)
            TableColumn(Text("Time", bundle: .module)) { step in
                Text(verbatim: step.time?.formatted(date: .omitted, time: .standard) ?? "")
            }
            .width(min: 60, ideal: 70)
            TableColumn(Text("Tool or Event", bundle: .module)) { step in
                Text(verbatim: RecordingWords.action(step))
            }
            TableColumn(Text("Outcome", bundle: .module)) { step in
                if let result = step.result {
                    Label(result.title, systemImage: result.symbolName)
                }
            }
            .width(min: 50, ideal: 70)
            TableColumn(Text("Has", bundle: .module)) { step in StepSymbols(step: step) }
                .width(min: 40, ideal: 50)
        }
        .accessibilityLabel(Text("Steps", bundle: .module))
        .accessibilityIdentifier("agents.recording.steps")
    }
}

// What a step has, as symbols with their words.
private struct StepSymbols: View {
    let step: RecordingModel.Step

    var body: some View {
        HStack(spacing: 4) {
            // Every step has its details.
            ForEach(step.media.filter { $0 != .details }, id: \.self) { media in
                Image(systemName: RecordingWords.symbolName(of: media, unchanged: step.unchanged))
                    .accessibilityLabel(RecordingWords.mediaLabel(media, unchanged: step.unchanged))
            }
        }
    }
}
