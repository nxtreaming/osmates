import AVKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import QuickLook
import SwiftUI

// The guest's bytes: a screen shows only verified and decoded as PNG of its index size (ADR-0107 point 12). The
// Tree and Details tabs are cut for the beta; Export… and `osmates recordings show` keep them (design 6, A10).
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
