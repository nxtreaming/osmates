import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPlatform
import OSMatesPresentation
import SwiftUI

// Quick Look's copies go when the recording closes (ADR-0107 points 10 and 13).
struct RecordingView: View {
    // The temporary folder is the person's, which other apps share.
    static let quickLookFolder = URL.temporaryDirectory.appending(
        path: Bundle.main.bundleIdentifier ?? "com.osmates.OSMates", directoryHint: .isDirectory
    ).appending(path: "Recording Screens", directoryHint: .isDirectory)

    let id: RecordingID
    @Environment(RecordingsModel.self) private var recordings
    @Environment(\.daemon) private var daemon
    @State private var model: RecordingModel?
    @State private var selection: RecordingModel.Step.ID?

    var body: some View {
        Group {
            if let model {
                if let problem = model.problem, model.export == nil {
                    ContentUnavailableView {
                        Label("The Recording Can’t Be Read", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(Explanation(problem).description)
                    }
                } else if model.export == nil {
                    ProgressView("Reading the recording’s span of the audit trail…")
                } else {
                    content(model)
                }
            } else {
                ProgressView()
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("Back", systemImage: "chevron.backward") { recordings.opened = nil }
                    .help("Show every recording")
                    .accessibilityIdentifier("agents.recording.back")
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Export…", systemImage: "square.and.arrow.up") { export() }
                    .accessibilityIdentifier("agents.recording.export")
            }
        }
        .task(id: id) {
            guard let daemon else { return }
            let files = HostFiles()
            let model = RecordingModel(
                id: id, recordings: daemon.recordings, audit: daemon.audit, reader: RecordingFileReader(files: files),
                files: files, quickLookFolder: Self.quickLookFolder)
            self.model = model
            await model.load()
            selection = model.steps.first { !$0.isSystem }?.id ?? model.steps.first?.id
        }
        .onDisappear { model?.close() }
    }

    private func content(_ model: RecordingModel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            RecordingHeader(model: model)
                .padding(12)
            if model.isOpen || !(model.export?.problems.isEmpty ?? true) {
                RecordingBanner(model: model)
            }
            Divider()
            HSplitView {
                Table(model.steps, selection: $selection) {
                    TableColumn("Step") { step in Text(step.id.formatted()) }
                        .width(min: 36, ideal: 44)
                    TableColumn("Time") { step in
                        Text(verbatim: step.time?.formatted(date: .omitted, time: .standard) ?? "")
                    }
                    .width(min: 70, ideal: 90)
                    TableColumn("Tool or Event") { step in
                        Text(step.isSystem ? ActivityText.operation(step.name) : step.name)
                    }
                    TableColumn("Outcome") { step in Text(RecordingText.outcome(step.result)) }
                        .width(min: 60, ideal: 80)
                    TableColumn("Has") { step in StepSymbols(step: step) }
                        .width(min: 70, ideal: 90)
                }
                .frame(minWidth: 360, idealWidth: 440)
                .accessibilityLabel("Steps")
                .accessibilityIdentifier("agents.recording.steps")
                Group {
                    if let step = model.steps.first(where: { $0.id == selection }) {
                        StepPane(model: model, step: step)
                            .id(step.id)
                    } else {
                        ContentUnavailableView("No Step Selected", systemImage: "list.number")
                    }
                }
                .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = id.description
        panel.canCreateDirectories = true
        panel.message = String(localized: "The trajectory, its images, trees, casts and videos go into a new folder.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await recordings.export(id, to: url) }
    }
}

private struct RecordingHeader: View {
    let model: RecordingModel

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
            GridRow {
                Text("Machine").foregroundStyle(.secondary)
                Text(verbatim: model.machine.map { "\($0.name) (\($0.system.rawValue), \($0.engine.rawValue))" } ?? "")
            }
            GridRow {
                Text("Agent").foregroundStyle(.secondary)
                Text(verbatim: model.export.map { "“\($0.document.agent.name)”" } ?? "")
            }
            GridRow {
                Text("Session").foregroundStyle(.secondary)
                Text(verbatim: model.export?.document.sessionID ?? "")
                    .textSelection(.enabled)
            }
            GridRow {
                Text("Span").foregroundStyle(.secondary)
                span
            }
            GridRow {
                Text("Ended").foregroundStyle(.secondary)
                Text(RecordingText.reason(model.closed?.reason))
            }
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }

    // The end shows its date only when it differs from the start's.
    @ViewBuilder private var span: some View {
        if let start = model.opened, let end = model.closed?.date, start <= end {
            Text(start..<end, format: .interval.year().month(.abbreviated).day().hour().minute().second())
        } else if let start = model.opened {
            Text(start, format: .dateTime.year().month(.abbreviated).day().hour().minute().second())
        }
    }
}

private struct RecordingBanner: View {
    let model: RecordingModel

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: "exclamationmark.triangle")
            VStack(alignment: .leading, spacing: 2) {
                ForEach(model.export?.problems ?? [], id: \.self) { problem in
                    Text(problem)
                }
            }
            Spacer()
            if model.isOpen {
                Button("Reload") { Task { await model.load() } }
            }
        }
        .font(.callout)
        .padding(10)
        .background(.yellow.opacity(0.15))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agents.recording.banner")
    }
}

// What a step has, as symbols with their words.
private struct StepSymbols: View {
    let step: RecordingModel.Step

    var body: some View {
        HStack(spacing: 4) {
            if step.media.contains(.screen) {
                Image(systemName: step.unchanged ? "photo.badge.checkmark" : "photo")
                    .accessibilityLabel(step.unchanged ? Text("Screen, unchanged") : Text("Screen"))
            }
            if step.media.contains(.video) {
                Image(systemName: "film").accessibilityLabel(Text("Video"))
            }
            if step.media.contains(.output) {
                Image(systemName: "terminal").accessibilityLabel(Text("Output"))
            }
            if step.media.contains(.tree) {
                Image(systemName: "list.bullet.indent").accessibilityLabel(Text("Tree"))
            }
        }
    }
}
