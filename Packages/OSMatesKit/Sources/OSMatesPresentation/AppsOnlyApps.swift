import Foundation
import ImageIO
import OSMatesApplication
import OSMatesDomain
import UniformTypeIdentifiers

// The guest's apps as the worker's Dock menu offers them, and what a launcher's Edit > Paste read, as the machine
// window's paste hands it over (ADR-0045, ADR-0249 points 2 and 11).
public enum AppsOnlyApps {
    public struct MenuItem: Hashable, Sendable {
        public var app: String
        public var title: String

        public init(app: String, title: String) {
            self.app = app
            self.title = title
        }
    }

    static let nameBytes = 128

    // By name as Finder sorts them, each escaped and cut as the Mac shows guest text; an id listed twice shows once,
    // by its UTF-16 units, as Windows tells ids apart.
    public static func menu(_ apps: [GuestApp]) -> [MenuItem] {
        var seen = Set<[UInt16]>()
        let items = apps.filter { seen.insert(Array($0.id.utf16)).inserted }.map { app in
            MenuItem(app: app.id, title: GuestText.cut(GuestText.escaped(app.name), maximumBytes: nameBytes).text)
        }
        return items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    // osmatesd writes a machine's launchers again for each new list of the guest's apps, which the guest changes at
    // will: one list each 30 s at most goes, the latest, while the setting going on or off goes at once (ADR-0249
    // point 12).
    public struct LauncherSyncs: Sendable {
        public enum Turn: Equatable, Sendable {
            case now
            // Ask the guest again then, for its latest list.
            case at(ContinuousClock.Instant)
            // That list went already.
            case done
        }

        public static var interval: Duration { .seconds(30) }

        private var began: ContinuousClock.Instant?
        private var synced: (digest: String, on: Bool)?

        public init() {}

        public func turn(digest: String, on: Bool, at now: ContinuousClock.Instant) -> Turn {
            if let synced {
                guard synced.on == on else { return .now }
                guard synced.digest != digest else { return .done }
            }
            guard let began, now < began + Self.interval else { return .now }
            return .at(began + Self.interval)
        }

        // A sync that fails counts too, as osmatesd may have written some launchers before it did.
        public mutating func begin(at now: ContinuousClock.Instant) {
            began = now
        }

        public mutating func done(digest: String, on: Bool) {
            synced = (digest, on)
        }
    }

    // Files alone when there are any, as Finder's names beside them are not the person's text. A TIFF becomes a PNG
    // here, off the main actor, unless its header gives a size past the clipboard's limits.
    @concurrent public static func pasted(
        text: String?, image: Data?, files: [String], concealed: Bool, changeCount: Int
    ) async -> PastedContent {
        var pasted = PastedContent(content: ClipboardContent(), isConcealed: concealed, changeCount: changeCount)
        guard files.isEmpty else {
            pasted.content.files = files
            return pasted
        }
        pasted.content.text = text
        guard let image else { return pasted }
        if let png = try? ClipboardImage(png: image) {
            pasted.content.image = png
            return pasted
        }
        guard let size = size(of: image) else { return pasted }
        guard ClipboardLimits.imageFits(width: size.width, height: size.height) else {
            let tooLarge = ClipboardError.imageTooLarge(width: size.width, height: size.height)
            pasted.leftOut.append(ClipboardLeftOut(.image, tooLarge.description))
            return pasted
        }
        pasted.content.image = png(from: image).flatMap { try? ClipboardImage(png: $0) }
        return pasted
    }

    static func size(of image: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(image as CFData, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (width, height)
    }

    static func png(from image: Data) -> Data? {
        let png = NSMutableData()
        guard let source = CGImageSourceCreateWithData(image as CFData, nil),
            let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil),
            let destination = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, decoded, nil)
        return CGImageDestinationFinalize(destination) ? png as Data : nil
    }
}
