import Foundation
import ImageIO
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The machine's last screen at fit size, or its system's symbol until it has one; the sidebar's rows show none
// (ADR-0155).
struct MachinePreview: View {
    let entry: LibraryEntry
    let thumbnail: MachineThumbnail?

    var body: some View {
        Group {
            if let image = thumbnail.flatMap({ ThumbnailImages.shared.image(of: entry.id, $0) }) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .accessibilityElement()
                    .accessibilityLabel(Text("Screen of \(entry.name)", bundle: .module))
                    .accessibilityAddTraits(.isImage)
            } else {
                Image(systemName: LibraryWords.symbolName(of: entry))
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                    .aspectRatio(16 / 10, contentMode: .fit)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: 240)
    }
}

// Decoded thumbnails by machine and picture, so that a view decodes its picture once.
@MainActor
final class ThumbnailImages {
    static let shared = ThumbnailImages()

    private let cache = NSCache<NSString, CGImage>()

    func image(of machine: VirtualMachineID, _ thumbnail: MachineThumbnail) -> CGImage? {
        let key = "\(machine)-\(thumbnail.takenAt.timeIntervalSinceReferenceDate)" as NSString
        if let image = cache.object(forKey: key) { return image }
        guard let source = CGImageSourceCreateWithData(thumbnail.png as CFData, nil),
            let image = CGImageSourceCreateThumbnailAtIndex(
                source, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: MachineThumbnail.maximumPixelSize,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                ] as CFDictionary)
        else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}
