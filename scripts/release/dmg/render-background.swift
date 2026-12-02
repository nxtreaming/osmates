import AppKit
import UniformTypeIdentifiers

// background.png and background@2x.png from background.svg, in sRGB without alpha, which dmgbuild joins into one
// HiDPI TIFF with tiffutil -cathidpicheck (ADR-0213). Run with `swift scripts/release/dmg/render-background.swift`.
let folder = URL(filePath: #filePath).deletingLastPathComponent()
guard let image = NSImage(contentsOf: folder.appending(path: "background.svg")) else {
    fatalError("background.svg is not an image")
}
for (scale, name) in [(1, "background.png"), (2, "background@2x.png")] {
    guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
        let context = CGContext(
            data: nil, width: Int(image.size.width) * scale, height: Int(image.size.height) * scale,
            bitsPerComponent: 8, bytesPerRow: 0, space: sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { fatalError("no context for \(name)") }
    context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    image.draw(in: NSRect(origin: .zero, size: image.size))
    NSGraphicsContext.current = nil
    guard let rendered = context.makeImage(),
        let file = CGImageDestinationCreateWithURL(
            folder.appending(path: name) as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { fatalError("no image for \(name)") }
    let dpi = 72 * scale
    CGImageDestinationAddImage(
        file, rendered, [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
    guard CGImageDestinationFinalize(file) else { fatalError("\(name) was not written") }
}
