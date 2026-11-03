import AVKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPlatform
import OSMatesPresentation
import SwiftUI

// The guest's bytes: a screen shows only verified and decoded as PNG of its index size (ADR-0107 point 12).
struct StepPane: View {
    let model: RecordingModel
    let step: RecordingModel.Step
    @State private var media: RecordingMedia = .details
    @State private var quickLook: URL?

    var body: some View {
        VStack(spacing: 0) {
            if step.media.count > 1 {
                Picker("Show", selection: $media) {
                    ForEach(step.media, id: \.self) { media in
                        Text(RecordingText.media(media)).tag(media)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(8)
                .accessibilityIdentifier("agents.recording.media")
            }
            Group {
                switch media {
                case .screen: ScreenView(model: model, step: step, quickLook: $quickLook)
                case .video: VideoView(model: model, step: step)
                case .output: OutputView(model: model, step: step)
                case .tree: TreeView(model: model, step: step)
                case .details: StepDetails(step: step)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { media = step.media.first ?? .details }
        .quickLookPreview($quickLook)
    }
}

private struct ScreenView: View {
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
                        .accessibilityLabel(RecordingText.screenLabel(step, width: width, height: height))
                        .accessibilityAddTraits(.isImage)
                        .accessibilityIdentifier("agents.recording.screen")
                        .focusable()
                        .onKeyPress(.space) {
                            showQuickLook()
                            return .handled
                        }
                        .contextMenu {
                            Button("Quick Look") { showQuickLook() }
                        }
                } else {
                    unavailable(Text("The screen is not a PNG of \(width) by \(height) pixels, so it is not shown."))
                }
            case .unavailable(let error)?:
                unavailable(Text(RecordingText.problem(error)))
            case nil:
                if isRead {
                    unavailable(Text("This step has no screen."))
                } else {
                    ProgressView()
                }
            }
        }
        .task(id: step.id) {
            state = await model.screen(of: step)
            if case .verified(let data, let width, let height)? = state {
                image = PNGScreen.image(from: data, width: width, height: height)
            }
            isRead = true
        }
    }

    private func showQuickLook() {
        Task { quickLook = try? await model.quickLookCopy(of: step) }
    }

    private func unavailable(_ text: Text) -> some View {
        ContentUnavailableView {
            Label("No Screen", systemImage: "photo")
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
                    Label("No Video", systemImage: "film")
                } description: {
                    Text(RecordingText.problem(error))
                }
            } else {
                ProgressView("Checking the video’s SHA-256…")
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
                        Text(note(text))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(6)
                    }
                }
            case .unavailable(let error)?:
                ContentUnavailableView {
                    Label("No Output", systemImage: "terminal")
                } description: {
                    Text(RecordingText.problem(error))
                }
            case nil:
                ProgressView()
            }
        }
        .task(id: step.id) { state = await model.output(of: step) }
    }

    private func note(_ text: AsciicastText) -> String {
        var parts: [String] = []
        if text.isCut {
            parts.append(String(localized: "Only the output’s start is shown."))
        }
        if text.unreadable > 0 {
            parts.append(String(localized: "\(text.unreadable) lines of the recording could not be read."))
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
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: node.element.name.isEmpty ? node.element.native : node.element.name)
                        Text(
                            verbatim: [node.element.role.rawValue, node.element.value].compactMap(\.self)
                                .joined(separator: " · ")
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
                .accessibilityLabel(RecordingText.media(.tree))
                .accessibilityIdentifier("agents.recording.tree")
            case .unavailable(let error)?:
                ContentUnavailableView {
                    Label("No Tree", systemImage: "list.bullet.indent")
                } description: {
                    Text(RecordingText.problem(error))
                }
            case nil:
                if isRead {
                    ContentUnavailableView("No Tree", systemImage: "list.bullet.indent")
                } else {
                    ProgressView()
                }
            }
        }
        .task(id: step.id) {
            state = await model.tree(of: step)
            isRead = true
        }
    }
}

private struct StepDetails: View {
    let step: RecordingModel.Step

    var body: some View {
        Form {
            Section {
                if let time = step.time {
                    LabeledContent("Time", value: ActivityText.preciseTime(time))
                }
                if let callID = step.callID {
                    LabeledContent("JSON-RPC ID", value: callID)
                }
                if let outcome = step.outcome {
                    LabeledContent("Outcome", value: outcome)
                } else if !step.message.isEmpty {
                    Text(step.message)
                }
            }
            if !step.pointer.isEmpty {
                Section("Pointer, in Display Pixels") {
                    ForEach(Array(step.pointer.enumerated()), id: \.offset) { _, pointer in
                        Text(RecordingText.pointer(pointer))
                    }
                }
            }
            ForEach(step.requests, id: \.seq) { request in
                Section("Request #\(request.seq): \(request.op)") {
                    ForEach(request.detail.keys.sorted(), id: \.self) { key in
                        LabeledContent(key, value: request.detail[key].map(ActivityText.value) ?? "")
                    }
                    if let outcome = request.outcome {
                        LabeledContent("Result", value: outcome.result.rawValue)
                        if let error = outcome.error {
                            LabeledContent("Error", value: error)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .textSelection(.enabled)
        .accessibilityIdentifier("agents.recording.details")
    }
}
