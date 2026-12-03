import AppKit
import ImageIO
import OSMatesApplication
import OSMatesDomain
import UniformTypeIdentifiers

// macOS asks before an app reads the general pasteboard, except in the person's paste: only Edit > Paste reads it.
@MainActor
public final class SystemPasteboard {
    // What password managers mark their items with (nspasteboard.org).
    static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    private let pasteboard: NSPasteboard

    public init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    // Files leave out the names and the icon Finder adds beside them. A TIFF within the limits waits to be encoded.
    public func readForPaste() -> PasteboardRead {
        var pasted = PastedContent(
            content: ClipboardContent(), isConcealed: pasteboard.types?.contains(Self.concealedType) == true,
            changeCount: pasteboard.changeCount)
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        if let urls = urls as? [URL], !urls.isEmpty {
            pasted.content.files = urls.map(\.path)
            return PasteboardRead(pasted: pasted)
        }
        pasted.content.text = pasteboard.string(forType: .string)
        if let png = pasteboard.data(forType: .png) {
            pasted.content.image = try? ClipboardImage(png: png)
        } else if let tiff = pasteboard.data(forType: .tiff), let size = PasteboardRead.size(of: tiff) {
            guard ClipboardLimits.imageFits(width: size.width, height: size.height) else {
                let tooLarge = ClipboardError.imageTooLarge(width: size.width, height: size.height)
                pasted.leftOut.append(ClipboardLeftOut(.image, tooLarge.description))
                return PasteboardRead(pasted: pasted)
            }
            return PasteboardRead(pasted: pasted, tiff: tiff)
        }
        return PasteboardRead(pasted: pasted)
    }
}

// What the pasteboard held when the person pasted, read inside the paste action.
public struct PasteboardRead: Sendable {
    var content: PastedContent
    var tiff: Data?

    init(pasted: PastedContent, tiff: Data? = nil) {
        content = pasted
        self.tiff = tiff
    }

    // A TIFF is encoded as a PNG here, off the main thread.
    @concurrent public func pasted() async -> PastedContent {
        var pasted = content
        if let tiff, let png = Self.png(fromTIFF: tiff) {
            pasted.content.image = try? ClipboardImage(png: png)
        }
        return pasted
    }

    // From the image's header, without decoding its pixels.
    static func size(of image: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(image as CFData, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (width, height)
    }

    static func png(fromTIFF tiff: Data) -> Data? {
        let png = NSMutableData()
        guard let source = CGImageSourceCreateWithData(tiff as CFData, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
            let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? png as Data : nil
    }
}

extension SystemPasteboard: HostPasteboard {
    // For this Mac only, so the person's other devices do not get the guest's content.
    public func write(_ content: ClipboardContent, concealed: Bool) async -> Int {
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        let items: [NSPasteboardItem]
        if let files = content.files, !files.isEmpty {
            items = files.map { path in
                let item = NSPasteboardItem()
                item.setString(URL(filePath: path, directoryHint: .checkFileSystem).absoluteString, forType: .fileURL)
                return item
            }
        } else {
            let item = NSPasteboardItem()
            if let text = content.text {
                item.setString(text, forType: .string)
            }
            if let image = content.image {
                item.setData(image.png, forType: .png)
                if let tiff = NSBitmapImageRep(data: image.png)?.tiffRepresentation {
                    item.setData(tiff, forType: .tiff)
                }
            }
            items = [item]
        }
        // Before the write: taking the items back from the general pasteboard would read it.
        if concealed {
            items[0].setData(Data(), forType: Self.concealedType)
        }
        pasteboard.writeObjects(items)
        return pasteboard.changeCount
    }

    public func clear() async -> Int {
        pasteboard.clearContents()
    }

    public var changeCount: Int {
        pasteboard.changeCount
    }
}
