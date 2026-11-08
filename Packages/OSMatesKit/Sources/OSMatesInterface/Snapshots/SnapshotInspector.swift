import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The chosen snapshot's screen, contents, Keep, size and what a revert to it does, caveat included (ADR-0155 point 10).
struct SnapshotInspector: View {
    let model: SnapshotsModel

    var body: some View {
        if let details = model.selected {
            Form {
                if details.hasScreen {
                    Section {
                        SnapshotScreen(model: model, details: details)
                    }
                }
                Section {
                    row(Text("Name", bundle: .module), details.record.name)
                    row(Text("Created", bundle: .module), Formats.precise(details.record.createdAt))
                    row(Text("Contents", bundle: .module), SnapshotWords.contents(details.record))
                    row(Text("Origin", bundle: .module), SnapshotWords.originDetail(details.record.origin))
                    // The Keep column's, which the keyboard reaches here: Tab does not go into a table's cells.
                    Toggle(
                        isOn: Binding(
                            get: { details.record.isKept },
                            set: { kept in Task { await model.setKept(details.record, kept) } })
                    ) {
                        Text("Keep", bundle: .module)
                    }
                    .help(String(localized: "Keep it when OSMates deletes older automatic snapshots", bundle: .module))
                    .accessibilityIdentifier("snapshots.keep")
                }
                Section(String(localized: "Size", bundle: .module)) {
                    if let size = SnapshotWords.size(details) {
                        row(Text("Files", bundle: .module), size)
                            .help(SnapshotWords.sizeHelp)
                    }
                    if let bytes = details.reclaimableBytes {
                        row(Text("Deleting It Frees", bundle: .module), Formats.fileSize(bytes))
                    }
                    if let bytes = details.savedStateBytes {
                        row(Text("Memory", bundle: .module), Formats.fileSize(bytes))
                    }
                }
                Section(String(localized: "Reverting", bundle: .module)) {
                    Text(verbatim: SnapshotWords.revertNote(model.afterwards(reverting: details.record)))
                    if details.record.isCrashConsistent {
                        Label {
                            Text(verbatim: SnapshotWords.caveat)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .symbolRenderingMode(.multicolor)
                        }
                        .accessibilityIdentifier("snapshots.caveat")
                    }
                }
            }
            .formStyle(.grouped)
            .accessibilityIdentifier("snapshots.inspector.details")
        } else {
            ContentUnavailableView(
                String(localized: "No Snapshot Selected", bundle: .module), systemImage: "clock.arrow.circlepath")
        }
    }

    private func row(_ label: Text, _ value: String) -> some View {
        ReadableRow(label) {
            Text(verbatim: value)
                .textSelection(.enabled)
        }
    }
}

// The saved screen at the inspector's width, decoded once a snapshot.
struct SnapshotScreen: View {
    let model: SnapshotsModel
    let details: SnapshotDetails
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 2)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .accessibilityElement()
                    .accessibilityLabel(Text("Screen of “\(details.record.name)”", bundle: .module))
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(Text("Loading the Screen", bundle: .module))
            }
        }
        .task(id: details.id) {
            image = SnapshotImages.shared.image(of: details.id)
            guard image == nil else { return }
            // A cancelled load is another snapshot's, whose image would show under this one's name.
            do {
                image = try await SnapshotImages.shared.load(details.id, from: model)
            } catch {}
        }
    }
}

@MainActor
final class SnapshotImages {
    static let shared = SnapshotImages()
    // Twice an inspector's widest column.
    static let maximumPixelSize = 840

    private let cache = NSCache<NSUUID, CGImage>()

    func image(of snapshot: UUID) -> CGImage? {
        cache.object(forKey: snapshot as NSUUID)
    }

    // The model's request goes on when the person chooses another snapshot, so a cancelled load throws once it ends.
    func load(_ snapshot: UUID, from model: SnapshotsModel) async throws -> CGImage? {
        if let cached = image(of: snapshot) { return cached }
        let png = await model.screen(of: snapshot)
        try Task.checkCancellation()
        return png.flatMap { decode($0, of: snapshot) }
    }

    // A PNG has no thumbnail of its own, so ImageIO makes one from the full image.
    func decode(_ png: Data, of snapshot: UUID) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
            let image = CGImageSourceCreateThumbnailAtIndex(
                source, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: Self.maximumPixelSize,
                    kCGImageSourceShouldCacheImmediately: true,
                ] as CFDictionary)
        else { return nil }
        cache.setObject(image, forKey: snapshot as NSUUID)
        return image
    }
}
