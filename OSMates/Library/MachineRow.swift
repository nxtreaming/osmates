import OSMatesPresentation
import SwiftUI

// A sidebar row: the screen, the name, the system and the state, and a creation's progress.
struct MachineRow: View {
    @Environment(LibraryModel.self) private var model
    let item: LibraryEntry

    var body: some View {
        HStack(spacing: 10) {
            ThumbnailView(item: item, thumbnail: model.thumbnails[item.id], maxPixelSize: 96)
                .frame(width: 64)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    if item.isHeadless, !item.isCreation {
                        badge(Text("Headless"))
                    }
                    if item.isTemporary {
                        badge(Text("Temporary"))
                    }
                    if !item.isInLibrary {
                        badge(Text("Not in Library"))
                    }
                }
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let progress = item.progress {
                    if let fraction = progress.fraction {
                        ProgressView(value: fraction)
                            .controlSize(.small)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityIdentifier("machine.\(item.name)")
    }

    private func badge(_ text: Text) -> some View {
        text
            .font(.caption2)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(.quaternary, in: Capsule())
            .foregroundStyle(.secondary)
    }

    private var systemTitle: String {
        item.systemTitle ?? CreationText.system(item.system)
    }

    private var subtitle: String {
        item.progress == nil ? "\(systemTitle) · \(CreationText.status(item))" : CreationText.status(item)
    }

    private var accessibilityLabel: String {
        item.isHeadless && !item.isCreation
            ? String(localized: "\(item.name), \(systemTitle), headless, \(CreationText.status(item))")
            : "\(item.name), \(systemTitle), \(CreationText.status(item))"
    }
}
