import AVKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import QuickLook
import SwiftUI

// The guest's bytes: a screen shows only verified and decoded as PNG of its index size, a tree only in the shape a
// capture lets through, every string escaped (ADR-0107 point 12).
struct StepPane: View {
    let model: RecordingModel
    let step: RecordingModel.Step
    @State private var media: RecordingMedia?
    @State private var quickLook: URL?

    var body: some View {
        VStack(spacing: 0) {
            if step.media.count > 1 {
                Picker(selection: Binding(get: { media ?? step.media.first }, set: { media = $0 })) {
                    ForEach(step.media, id: \.self) { media in
                        Text(verbatim: RecordingWords.media(media)).tag(RecordingMedia?.some(media))
                    }
                } label: {
                    Text("Show", bundle: .module)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(8)
                .accessibilityIdentifier("agents.recording.media")
            }
            Group {
                switch media ?? step.media.first {
                case .screen: ScreenView(model: model, step: step, quickLook: $quickLook)
                case .video: VideoView(model: model, step: step)
                case .output: OutputView(model: model, step: step)
                case .tree: TreeView(model: model, step: step)
                case .details: StepDetails(step: step)
                case nil:
                    ContentUnavailableView {
                        Label {
                            Text("Nothing to Show", bundle: .module)
                        } icon: {
                            Image(systemName: "list.bullet.rectangle")
                        }
                    } description: {
                        Text("This step recorded no screen, video or output.", bundle: .module)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .quickLookPreview($quickLook)
    }
}

private struct ScreenView: View {
    @Environment(\.agentsHandlers) private var handlers
    let model: RecordingModel
    let step: RecordingModel.Step
    @Binding var quickLook: URL?
    @State private var state: RecordingModel.ScreenState?
    @State private var image: CGImage?
    @State private var isRead = false

    var body: some View {
        Group {
            switch state {
            case .verified(_, let width, let height)?:
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(8)
                        .accessibilityElement()
                        .accessibilityLabel(RecordingWords.screenLabel(step, width: width, height: height))
                        .accessibilityAddTraits(.isImage)
                        .accessibilityIdentifier("agents.recording.screen")
                        .focusable()
                        .onKeyPress(.space) {
                            showQuickLook()
                            return .handled
                        }
                        .contextMenu {
                            Button {
                                showQuickLook()
                            } label: {
                                Text("Quick Look", bundle: .module)
                            }
                        }
                } else {
                    unavailable(
                        Text(
                            "The screen is not a PNG of \(width) by \(height) pixels, so it is not shown.",
                            bundle: .module))
                }
            case .unavailable(let error)?:
                unavailable(Text(verbatim: RecordingWords.problem(error)))
            case nil:
                if isRead {
                    unavailable(Text("This step has no screen.", bundle: .module))
                } else {
                    ProgressView()
                        .accessibilityLabel(Text("Loading the Screen", bundle: .module))
                }
            }
        }
        .task(id: step.id) {
            state = await model.screen(of: step)
            if case .verified(let data, let width, let height)? = state {
                image = handlers.screenImage(data, width, height)
            }
            isRead = true
        }
    }

    private func showQuickLook() {
        Task { quickLook = try? await model.quickLookCopy(of: step) }
    }

    private func unavailable(_ text: Text) -> some View {
        ContentUnavailableView {
            Label {
                Text("No Screen", bundle: .module)
            } icon: {
                Image(systemName: "photo")
            }
        } description: {
            text
        }
    }
}

private struct VideoView: View {
    let model: RecordingModel
    let step: RecordingModel.Step
    @State private var state: RecordingModel.VideoState?
    @State private var player: AVPlayer?

    var body: some View {
        Group {
            if let player {
                VideoPlayer(player: player)
                    .accessibilityIdentifier("agents.recording.video")
            } else if case .unavailable(let error)? = state {
                ContentUnavailableView {
                    Label {
                        Text("No Video", bundle: .module)
                    } icon: {
                        Image(systemName: "film")
                    }
                } description: {
                    Text(verbatim: RecordingWords.problem(error))
                }
            } else {
                ProgressView {
                    Text("Checking the video…", bundle: .module)
                }
            }
        }
        .task(id: step.id) {
            state = await model.video(of: step)
            if case .ready(let url, let at)? = state {
                let player = AVPlayer(url: url)
                await player.seek(
                    to: CMTime(seconds: at, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                self.player = player
            }
        }
        .onDisappear { player?.pause() }
    }
}

private struct OutputView: View {
    let model: RecordingModel
    let step: RecordingModel.Step
    @State private var state: RecordingModel.OutputState?

    var body: some View {
        Group {
            switch state {
            case .text(let text)?:
                VStack(alignment: .leading, spacing: 0) {
                    OutputTextView(text: text)
                        .accessibilityIdentifier("agents.recording.output")
                    if text.isCut || text.unreadable > 0 {
                        Text(verbatim: note(text))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(6)
                    }
                }
            case .unavailable(let error)?:
                ContentUnavailableView {
                    Label {
                        Text("No Output", bundle: .module)
                    } icon: {
                        Image(systemName: "terminal")
                    }
                } description: {
                    Text(verbatim: RecordingWords.problem(error))
                }
            case nil:
                ProgressView()
                    .accessibilityLabel(Text("Loading the Output", bundle: .module))
            }
        }
        .task(id: step.id) { state = await model.output(of: step) }
    }

    private func note(_ text: AsciicastText) -> String {
        var parts: [String] = []
        if text.isCut {
            parts.append(String(localized: "Only the output’s start is shown.", bundle: .module))
        }
        if text.unreadable > 0 {
            parts.append(
                String(localized: "\(text.unreadable) lines of the recording could not be read.", bundle: .module))
        }
        return parts.joined(separator: " ")
    }
}

private struct TreeView: View {
    let model: RecordingModel
    let step: RecordingModel.Step
    @State private var state: RecordingModel.TreeState?
    @State private var isRead = false

    var body: some View {
        Group {
            switch state {
            case .tree(let nodes)?:
                List(nodes, children: \.children) { node in
                    LabeledContent {
                        if let value = node.element.value {
                            Text(verbatim: value)
                                .foregroundStyle(.primary)
                        }
                    } label: {
                        Text(verbatim: RecordingWords.element(node.element))
                        Text(verbatim: node.element.role.rawValue)
                    }
                    .accessibilityElement(children: .combine)
                }
                .accessibilityLabel(Text("Tree", bundle: .module))
                .accessibilityIdentifier("agents.recording.tree")
            case .unavailable(let error)?:
                unavailable(Text(verbatim: RecordingWords.problem(error)))
            case nil:
                if isRead {
                    unavailable(Text("This step has no tree.", bundle: .module))
                } else {
                    ProgressView()
                        .accessibilityLabel(Text("Loading the Tree", bundle: .module))
                }
            }
        }
        .task(id: step.id) {
            state = await model.tree(of: step)
            isRead = true
        }
    }

    private func unavailable(_ text: Text) -> some View {
        ContentUnavailableView {
            Label {
                Text("No Tree", bundle: .module)
            } icon: {
                Image(systemName: "list.bullet.indent")
            }
        } description: {
            text
        }
    }
}

// What the trail recorded of the step: its time, the call, its outcome, the pointer's actions and each request.
private struct StepDetails: View {
    let step: RecordingModel.Step

    var body: some View {
        Form {
            Section {
                if let time = step.time {
                    ReadableRow(Text("Time", bundle: .module), value: ActivityWords.preciseTime(time))
                }
                if let callID = step.callID {
                    ReadableRow(Text("JSON-RPC ID", bundle: .module), value: callID)
                }
                if let outcome = step.outcome {
                    ReadableRow(Text("Outcome", bundle: .module), value: outcome)
                } else if !step.message.isEmpty {
                    Text(verbatim: step.message)
                }
            }
            if !step.pointer.isEmpty {
                Section {
                    ForEach(Array(step.pointer.enumerated()), id: \.offset) { _, pointer in
                        Text(verbatim: RecordingWords.pointer(pointer))
                    }
                } header: {
                    Text("Pointer, in Display Pixels", bundle: .module)
                }
            }
            ForEach(step.requests, id: \.seq) { request in
                Section {
                    ReadableRow(Text("Operation", bundle: .module), value: request.op)
                    ForEach(request.detail.keys.sorted(), id: \.self) { key in
                        ReadableRow(Text(verbatim: key), value: request.detail[key].map(ActivityWords.value) ?? "")
                    }
                    if let outcome = request.outcome {
                        ReadableRow(Text("Result", bundle: .module), value: outcome.result.title)
                        if let error = outcome.error {
                            ReadableRow(Text("Error", bundle: .module), value: error)
                        }
                    }
                } header: {
                    Text("Request \(request.seq.formatted(.number.grouping(.never)))", bundle: .module)
                }
            }
        }
        .formStyle(.grouped)
        .textSelection(.enabled)
        .accessibilityIdentifier("agents.recording.details")
    }
}
