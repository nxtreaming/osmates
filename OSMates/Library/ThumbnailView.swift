import ImageIO
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A machine's screen, decoded once at the size it shows, or its system's symbol while it has none.
struct ThumbnailView: View {
    let item: LibraryEntry
    let thumbnail: MachineThumbnail?
    let maxPixelSize: Int

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(.quaternary)
            if let image = thumbnail.flatMap({
                ThumbnailImages.shared.image(of: item.id, $0, maxPixelSize: maxPixelSize)
            }) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                    .accessibilityElement()
                    .accessibilityLabel(Text("Screen of \(item.name)"))
                    .accessibilityAddTraits(.isImage)
            } else {
                Image(systemName: CreationText.symbol(item.system))
                    .font(.system(size: CGFloat(maxPixelSize) / 8, weight: .light))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .aspectRatio(16 / 10, contentMode: .fit)
    }

    private var corner: CGFloat {
        maxPixelSize > 200 ? 10 : 4
    }
}

// Decoded thumbnails by machine, picture and size, so that a row decodes its picture once.
@MainActor
final class ThumbnailImages {
    static let shared = ThumbnailImages()

    private let cache = NSCache<NSString, CGImage>()

    func image(of machine: VirtualMachineID, _ thumbnail: MachineThumbnail, maxPixelSize: Int) -> CGImage? {
        let key = "\(machine)-\(thumbnail.takenAt.timeIntervalSinceReferenceDate)-\(maxPixelSize)" as NSString
        if let image = cache.object(forKey: key) { return image }
        guard let source = CGImageSourceCreateWithData(thumbnail.png as CFData, nil),
            let image = CGImageSourceCreateThumbnailAtIndex(
                source, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                ] as CFDictionary)
        else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}
