import CoreGraphics
import Foundation
import ImageIO
import OSMatesDomain
import UniformTypeIdentifiers

// A recording's screen, decoded by ImageIO only as PNG and only at the size its index line gives (ADR-0107 point 12).
public enum PNGScreen {
    public static func image(
        from data: Data, width: Int, height: Int, macOS: HostMacOS = SystemHostFacts.macOS
    ) -> CGImage? {
        // Only PNG, the type osmatesd wrote; any other reader of ImageIO stays out: by ImageIO's allow list from macOS
        // 27 on, by the signature before (ADR-0221).
        let options: CFDictionary?
        if macOS.has(.imageTypeAllowList), #available(macOS 27.0, *) {
            options = [kCGImageSourceAllowableTypes: [UTType.png.identifier as CFString]] as CFDictionary
        } else {
            guard PNGSignature.starts(data) else { return nil }
            options = nil
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
            CGImageSourceGetType(source) as String? == UTType.png.identifier, CGImageSourceGetCount(source) == 1,
            let image = CGImageSourceCreateImageAtIndex(source, 0, options), image.width == width,
            image.height == height
        else { return nil }
        return image
    }
}
