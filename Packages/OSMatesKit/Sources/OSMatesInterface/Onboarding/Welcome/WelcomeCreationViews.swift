import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The first machines' progress in the library's words: on the bar's leading side from the machine's page on, and at
// full width on the last page, always text above the bar. Plain text and a system ProgressView, never glass
// (visual-design §9).
struct WelcomeCreation: Identifiable {
    enum Kind: Hashable {
        case waiting, downloading, working, ready, failed
    }

    let id: String
    let name: String
    let kind: Kind
    let fraction: Double?
    let text: String

    init(_ creation: FirstMachineStep.Creation) {
        id = creation.id
        name = creation.name
        switch creation.state {
        case .waiting, .gone:
            kind = .waiting
            fraction = nil
            text = CreationWords.line(
                creation.name, CreationWords.phase(CreationProgress(.preparing), system: creation.system))
        case .creating(let progress):
            let progress = progress ?? CreationProgress(.preparing)
            kind = progress.phase == .downloading && !creation.isStalled ? .downloading : .working
            fraction = progress.fraction
            text = CreationWords.line(
                creation.name,
                CreationWords.phase(
                    progress, system: creation.system, timeLeft: creation.timeLeft, isStalled: creation.isStalled))
        case .ready:
            kind = .ready
            fraction = nil
            text = CreationWords.ready(creation.name)
        case .failed:
            kind = .failed
            fraction = nil
            text = CreationWords.failed(creation.name)
        }
    }

    var isUnderWay: Bool {
        kind != .ready && kind != .failed
    }

    static func shown(_ creations: [FirstMachineStep.Creation]) -> [WelcomeCreation] {
        creations.filter { $0.state != .gone }.map(WelcomeCreation.init)
    }
}

// The bar's leading side: one creation as its line over a small bar, two as a line each with a ring.
struct WelcomeCreationStrip: View {
    let creations: [WelcomeCreation]
    let show: () -> Void

    var body: some View {
        if creations.count == 1, let creation = creations.first, creation.isUnderWay {
            VStack(alignment: .leading, spacing: 6) {
                WelcomeStatusText(creation.text)
                WelcomeCreationBar(fraction: creation.fraction)
                    .controlSize(.small)
            }
            .creationAccessibility(creation)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(creations) { creation in
                    HStack(spacing: 6) {
                        HStack(spacing: 6) {
                            WelcomeCreationGlyph(creation: creation)
                            WelcomeStatusText(creation.text)
                        }
                        .creationAccessibility(creation)
                        if creation.kind == .failed {
                            Button(action: show) {
                                Text("Show", bundle: .module)
                            }
                            .buttonStyle(.link)
                            .font(.callout)
                            .fixedSize()
                            .accessibilityIdentifier("welcome.creation.show")
                        }
                    }
                }
            }
            .animation(.smooth, value: creations.map(\.kind))
        }
    }
}

// The last page's progress at the column's width, the words above the bar as on the strip.
struct WelcomeCreationRow: View {
    let creation: WelcomeCreation

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            WelcomeStatusText(creation.text)
            if creation.isUnderWay {
                WelcomeCreationBar(fraction: creation.fraction)
            }
        }
        .creationAccessibility(creation)
    }
}

struct WelcomeCreationBar: View {
    let fraction: Double?

    var body: some View {
        if let fraction {
            ProgressView(value: fraction)
        } else {
            ProgressView()
                .progressViewStyle(.linear)
        }
    }
}

// A ring drawn to the download's fraction; other phases spin and keep their percent in the words.
struct WelcomeCreationGlyph: View {
    let creation: WelcomeCreation

    var body: some View {
        Group {
            switch creation.kind {
            case .downloading:
                if let fraction = creation.fraction {
                    Image(systemName: "arrow.down.circle", variableValue: fraction)
                        .symbolVariableValueMode(.draw)
                } else {
                    ProgressView().controlSize(.small)
                }
            case .waiting, .working:
                ProgressView().controlSize(.small)
            case .ready:
                Image(systemName: "checkmark.circle")
                    .transition(.symbolEffect(.drawOn))
            case .failed:
                Image(systemName: "exclamationmark.triangle")
            }
        }
        .imageScale(.large)
        // In the label color: in the secondary one the drawn part of the ring was hard to tell from the rest.
        .symbolRenderingMode(.hierarchical)
        .frame(width: WelcomeWindowView.glyphSize, height: WelcomeWindowView.glyphSize)
        .accessibilityHidden(true)
    }
}

struct WelcomeStatusText: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(verbatim: text)
            .font(.callout)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(text)
    }
}

extension View {
    // One element: "Creating “ubuntu”", with its phase as the value.
    fileprivate func creationAccessibility(_ creation: WelcomeCreation) -> some View {
        accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: CreationWords.creating(creation.name)))
            .accessibilityValue(Text(verbatim: creation.text))
    }
}
