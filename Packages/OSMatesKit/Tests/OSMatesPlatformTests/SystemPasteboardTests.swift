import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesPlatform

// On a pasteboard of its own name, which macOS does not ask the user about as it asks about the general one.
@MainActor @Suite(.timeLimit(.minutes(1))) struct SystemPasteboardTests {
    let named = NSPasteboard(name: NSPasteboard.Name("com.osmates.tests.\(UUID().uuidString)"))

    var pasteboard: SystemPasteboard { SystemPasteboard(pasteboard: named) }

    static func png(width: Int = 3, height: Int = 2) throws -> Data {
        let representation = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try #require(representation.representation(using: .png, properties: [:]))
    }

    @Test func readsTextImagesAndFileURLs() async throws {
        named.clearContents()
        named.setString("Xin chào", forType: .string)
        named.setData(try Self.png(), forType: .png)

        let pasted = await pasteboard.readForPaste().pasted()

        #expect(pasted.content.text == "Xin chào")
        #expect(pasted.content.image?.width == 3 && pasted.content.image?.height == 2)
        #expect(pasted.changeCount == named.changeCount && !pasted.isConcealed)

        named.clearContents()
        named.writeObjects([NSURL(fileURLWithPath: "/Users/dat/a.txt"), NSURL(fileURLWithPath: "/Users/dat/b")])
        named.addTypes([.string], owner: nil)
        named.setString("a.txt", forType: .string)
        #expect(
            await pasteboard.readForPaste().pasted().content
                == ClipboardContent(files: ["/Users/dat/a.txt", "/Users/dat/b"]))
        named.releaseGlobally()
    }

    @Test func writesPNGAndTIFFAndReadsPNG() async throws {
        let png = try Self.png()
        _ = await pasteboard.write(
            ClipboardContent(text: "both", image: try ClipboardImage(png: png)), concealed: false)

        #expect(named.data(forType: .png) == png)
        #expect(named.data(forType: .tiff).flatMap(NSBitmapImageRep.init(data:))?.pixelsWide == 3)
        #expect(named.string(forType: .string) == "both")

        named.clearContents()
        named.setData(try #require(NSBitmapImageRep(data: png)?.tiffRepresentation), forType: .tiff)
        let image = try #require(await pasteboard.readForPaste().pasted().content.image)
        #expect(image.width == 3 && image.height == 2)
        #expect(image.png.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
        named.releaseGlobally()
    }

    // Its header tells the TIFF's size, so one over the limits is not decoded.
    @Test func leavesOutATIFFOverTheLimits() async throws {
        let wide = try Self.png(width: ClipboardLimits.maximumSide + 1, height: 1)
        named.clearContents()
        named.setData(try #require(NSBitmapImageRep(data: wide)?.tiffRepresentation), forType: .tiff)

        let read = pasteboard.readForPaste()

        #expect(read.tiff == nil)
        let pasted = await read.pasted()
        #expect(pasted.content.image == nil && pasted.leftOut.map(\.part) == [.image])
        named.releaseGlobally()
    }

    @Test func marksConcealedContent() async throws {
        let text = await pasteboard.write(ClipboardContent(text: "hunter2"), concealed: true)

        #expect(named.types?.contains(SystemPasteboard.concealedType) == true)
        #expect(pasteboard.readForPaste().content.isConcealed)
        #expect(named.changeCount == text, "one write")

        let files = ClipboardContent(files: ["/Users/dat/a.txt", "/Users/dat/b.txt"])
        let concealedFiles = await pasteboard.write(files, concealed: true)
        #expect(named.pasteboardItems?.first?.types.contains(SystemPasteboard.concealedType) == true)
        let pasted = pasteboard.readForPaste().content
        #expect(pasted.isConcealed && pasted.content == files)
        #expect(named.changeCount == concealedFiles)

        _ = await pasteboard.write(ClipboardContent(files: ["/Users/dat/a.txt"]), concealed: false)
        #expect(named.types?.contains(SystemPasteboard.concealedType) == false)
        #expect(pasteboard.readForPaste().content.content == ClipboardContent(files: ["/Users/dat/a.txt"]))
        named.releaseGlobally()
    }

    @Test func reportsTheChangeCountOfItsWrite() async throws {
        let written = await pasteboard.write(ClipboardContent(text: "x"), concealed: false)
        #expect(written == named.changeCount)
        #expect(pasteboard.readForPaste().content.changeCount == written)
        #expect(pasteboard.changeCount == written)

        let concealed = await pasteboard.write(ClipboardContent(text: "hunter2"), concealed: true)
        #expect(concealed == named.changeCount && concealed > written)

        let cleared = await pasteboard.clear()
        #expect(cleared == named.changeCount && cleared > concealed)
        #expect(await pasteboard.readForPaste().pasted().content.isEmpty)
        named.releaseGlobally()
    }
}
