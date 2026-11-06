import ImageIO
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// The sidebar's rows show no screen; Overview and a creation's detail do (ADR-0155).
struct ThumbnailView: View {
    let item: LibraryEntry
    let thumbnail: MachineThumbnail?
    let maxPixelSize: Int

    var body: some View {
        if let image = thumbnail.flatMap({
            ThumbnailImages.shared.image(of: item.id, $0, maxPixelSize: maxPixelSize)
        }) {
            Image(decorative: image, scale: 1)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .accessibilityElement()
                .accessibilityLabel(Text("Screen of \(item.name)"))
                .accessibilityAddTraits(.isImage)
        } else {
            Image(systemName: LibraryWords.symbolName(of: item))
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .aspectRatio(16 / 10, contentMode: .fit)
                .accessibilityHidden(true)
        }
    }
}

// Decoded thumbnails by machine, picture and size, so that a view decodes its picture once.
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
